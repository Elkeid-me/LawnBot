defmodule LawnBot.Adapters.Lark.API do
  @moduledoc false

  alias :persistent_term, as: PersistentTerm
  alias LawnBot.Attachment
  alias LawnBot.Response
  alias LawnBot.TokenStore
  alias LawnBot.Utils

  @image_extensions ~w(.png .jpg .jpeg .gif .webp .bmp)

  @type api_error() ::
          {:error, {:lark_api, integer(), term(), String.t()}}
          | {:error, {:unexpected_response, integer(), term()}}
          | {:error, {:invalid_field_type, String.t()}}
          | {:error, String.t()}

  @doc """
  Fetches a tenant access token and its lifetime in seconds.

  Uses the OAuth 2.0 client credentials endpoint
  `POST {accounts_url}/oauth/v3/token`. The optional `scope` field is built
  from the configured `:permissions`; when it is empty, the platform uses all
  application-identity scopes activated for the app in the tenant.
  """
  @spec fetch_tenant_token(String.t(), atom()) ::
          {:ok, %{access_token: String.t(), expires_in: pos_integer()}} | api_error()
  def fetch_tenant_token(token_url, name) do
    body = [
      grant_type: "client_credentials",
      client_id: PersistentTerm.get({name, :app_id}),
      client_secret: PersistentTerm.get({name, :app_secret})
    ]

    body =
      case PersistentTerm.get({name, :permissions}, []) do
        [] -> body
        scopes -> Keyword.put(body, :scope, Enum.join(scopes, " "))
      end

    case request(:post, token_url, form: body, finch: finch(name)) do
      {:ok, %{"access_token" => access_token, "expires_in" => expires_in}}
      when is_binary(access_token) and access_token != "" and is_integer(expires_in) ->
        {:ok, %{access_token: access_token, expires_in: expires_in}}

      {:ok, _body} ->
        {:error, {:invalid_field_type, "missing access_token or expires_in"}}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Requests a WebSocket endpoint from the Lark/Feishu open platform.
  """
  @spec fetch_ws_endpoint(String.t(), atom()) ::
          {:ok, %{url: String.t(), service_id: integer(), ping_interval: pos_integer()}}
          | api_error()
  def fetch_ws_endpoint(ws_endpoint_url, name) do
    body = %{
      "AppID" => PersistentTerm.get({name, :app_id}),
      "AppSecret" => PersistentTerm.get({name, :app_secret})
    }

    case request(:post, ws_endpoint_url,
           json: body,
           headers: %{"locale" => "zh"},
           finch: finch(name)
         ) do
      {:ok, %{"data" => %{"URL" => url, "ClientConfig" => %{"PingInterval" => seconds}}}}
      when is_binary(url) and url != "" and is_integer(seconds) ->
        case service_id(url) do
          {:ok, service_id} ->
            {:ok, %{url: url, service_id: service_id, ping_interval: max(seconds * 1_000, 10_000)}}

          :error ->
            {:error, {:invalid_field_type, "missing service_id in websocket URL"}}
        end

      {:ok, _body} ->
        {:error, {:invalid_field_type, "invalid websocket endpoint response"}}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Sends a `LawnBot.Response` through the Lark/Feishu messaging API.
  """
  @spec send_response(map(), atom(), String.t(), Response.t()) :: :ok | api_error()
  def send_response(urls, name, token, %Response{action: action} = response)
      when action in [:reply, :new_message] do
    with {:ok, messages} <- build_messages(urls, name, token, response) do
      send_messages(urls, name, token, response, messages)
    end
  end

  def send_response(_urls, _name, _token, _response), do: :ok

  defp send_messages(urls, name, token, response, messages) do
    Enum.reduce_while(messages, :ok, fn message, :ok ->
      send_message_result(urls, name, token, response, message)
    end)
  end

  defp send_message_result(urls, name, token, response, {msg_type, content}) do
    case send_one(urls, name, token, response, msg_type, content) do
      :ok -> {:cont, :ok}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  defp build_messages(urls, name, token, response) do
    text_messages =
      if is_binary(response.text) and response.text != "" do
        [{"text", JSON.encode!(%{"text" => response.text})}]
      else
        []
      end

    with {:ok, attachment_messages} <-
           build_attachment_messages(urls, name, token, response.attachment) do
      {:ok, text_messages ++ attachment_messages}
    end
  end

  defp build_attachment_messages(_urls, _name, _token, nil), do: {:ok, []}

  defp build_attachment_messages(urls, name, token, attachment) do
    with {:ok, resolved} <- resolve_attachment(urls, name, token, attachment),
         {:ok, msg_type, key} <- upload_attachment(urls, name, token, resolved) do
      content =
        case msg_type do
          "image" -> JSON.encode!(%{"image_key" => key})
          "file" -> JSON.encode!(%{"file_key" => key})
        end

      {:ok, [{msg_type, content}]}
    end
  end

  defp upload_attachment(urls, name, token, %{
         binary: binary,
         filename: filename,
         content_type: content_type
       }) do
    if image?(filename, content_type) do
      upload_image_message(urls, name, token, binary, filename, content_type)
    else
      upload_file_message(urls, name, token, binary, filename, content_type)
    end
  end

  defp upload_image_message(urls, name, token, binary, filename, content_type) do
    with {:ok, key} <- upload_image(urls, name, token, binary, filename, content_type) do
      {:ok, "image", key}
    end
  end

  defp upload_file_message(urls, name, token, binary, filename, content_type) do
    with {:ok, key} <- upload_file(urls, name, token, binary, filename, content_type) do
      {:ok, "file", key}
    end
  end

  defp resolve_attachment(_urls, _name, _token, {:binary, binary}) when is_binary(binary) do
    {:ok, %{binary: binary, filename: "attachment", content_type: nil}}
  end

  defp resolve_attachment(_urls, _name, _token, {:path, path}) when is_binary(path) do
    case File.read(path) do
      {:ok, binary} ->
        {:ok,
         %{
           binary: binary,
           filename: Path.basename(path),
           content_type: MIME.from_path(path)
         }}

      {:error, reason} ->
        {:error, "failed to read attachment: #{:file.format_error(reason)}"}
    end
  end

  defp resolve_attachment(urls, name, token, {:url, url}) when is_binary(url) do
    fetch_remote(url, urls, name, token)
  end

  defp resolve_attachment(urls, name, token, %Attachment{} = attachment) do
    if is_binary(attachment.url) do
      with {:ok, remote} <- fetch_remote(attachment.url, urls, name, token) do
        {:ok,
         %{
           binary: remote.binary,
           filename: attachment.filename || remote.filename,
           content_type: attachment.mime_type || remote.content_type
         }}
      end
    else
      {:error, "attachment has no url"}
    end
  end

  defp resolve_attachment(_urls, _name, _token, _attachment), do: {:error, "unsupported attachment"}

  defp fetch_remote(url, urls, name, _token) do
    # Message resources live behind the OpenAPI and require the tenant token;
    # other URLs are public and must not receive it.
    response =
      if String.starts_with?(url, urls.messages <> "/") do
        authorized_request(name, fn token ->
          Req.get(url, finch: finch(name), headers: auth_header(token))
        end)
      else
        Req.get(url, finch: finch(name))
      end

    case response do
      {:ok, %Req.Response{status: 200, body: body} = response} when is_binary(body) ->
        {:ok,
         %{
           binary: body,
           filename: filename_from_url(url),
           content_type: response |> Req.Response.get_header("content-type") |> List.first()
         }}

      {:ok, %Req.Response{status: status}} ->
        {:error, "failed to download attachment: HTTP #{status}"}

      {:error, exception} ->
        {:error, Exception.message(exception)}
    end
  end

  defp upload_image(urls, name, token, binary, filename, content_type) do
    fields = [
      image_type: "message",
      image: {binary, filename: filename, content_type: content_type || "application/octet-stream"}
    ]

    with {:ok, body} <-
           request(:post, urls.images,
             headers: auth_header(token),
             form_multipart: fields,
             finch: finch(name)
           ) do
      check_key(get_in(body, ["data", "image_key"]))
    end
  end

  defp upload_file(urls, name, token, binary, filename, content_type) do
    fields = [
      file_type: "stream",
      file_name: filename,
      file: {binary, filename: filename, content_type: content_type || "application/octet-stream"}
    ]

    with {:ok, body} <-
           request(:post, urls.files,
             headers: auth_header(token),
             form_multipart: fields,
             finch: finch(name)
           ) do
      check_key(get_in(body, ["data", "file_key"]))
    end
  end

  defp send_one(urls, name, token, response, msg_type, content) do
    case_result =
      case response.action do
        :reply ->
          request(
            :post,
            urls.messages <> "/" <> response.reply_message_id <> "/reply",
            headers: auth_header(token),
            json: %{"content" => content, "msg_type" => msg_type},
            finch: finch(name)
          )

        :new_message ->
          request(
            :post,
            urls.messages,
            params: [receive_id_type: "chat_id"],
            headers: auth_header(token),
            json: %{
              "receive_id" => response.session_id,
              "content" => content,
              "msg_type" => msg_type
            },
            finch: finch(name)
          )
      end

    case case_result do
      {:ok, _body} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp request(method, url, options) do
    authorized? = has_authorization?(options)
    name = options |> Keyword.get(:finch, []) |> Keyword.get(:pool_tag)

    request_fun = fn token ->
      options = if authorized?, do: put_authorization(options, token), else: options
      Req.request([method: method, url: url] ++ options)
    end

    result =
      if authorized?, do: authorized_request(name, request_fun), else: request_fun.(nil)

    case result do
      {:ok, %Req.Response{status: status, body: %{"code" => 0} = body}}
      when status in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: %{"code" => code} = body}} ->
        {:error, {:lark_api, status, code, error_message(body)}}

      {:ok, %Req.Response{status: status, body: %{"error" => error} = body}} ->
        {:error, {:lark_api, status, body["code"] || 0, body["error_description"] || error}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:unexpected_response, status, body}}

      {:error, exception} ->
        {:error, Exception.message(exception)}
    end
  end

  defp authorized_request(name, request_fun) do
    case request_fun.(TokenStore.get(name)) do
      {:ok, %Req.Response{status: 401}} ->
        request_fun.(TokenStore.get(name))

      response ->
        response
    end
  end

  defp has_authorization?(options) do
    options
    |> Keyword.get(:headers, %{})
    |> Enum.any?(fn {key, _value} -> String.downcase(to_string(key)) == "authorization" end)
  end

  defp put_authorization(options, token) do
    headers =
      options
      |> Keyword.get(:headers, %{})
      |> Map.new()
      |> Map.put("authorization", "Bearer #{token}")

    Keyword.put(options, :headers, headers)
  end

  defp error_message(body) do
    body["error_description"] || body["msg"] || body["error"] || ""
  end

  defp auth_header(token), do: %{"authorization" => "Bearer #{token}"}

  defp finch(name), do: [name: LawnBot.Finch, pool_tag: name]

  defp check_key(value) do
    case Utils.check_empty_string(value) do
      {:ok, key} -> {:ok, key}
      {:error, message} -> {:error, {:invalid_field_type, message}}
    end
  end

  defp image?(filename, content_type) do
    (is_binary(content_type) and String.starts_with?(content_type, "image/")) or
      Path.extname(String.downcase(filename)) in @image_extensions
  end

  defp filename_from_url(url) do
    case URI.parse(url).path do
      nil -> "attachment"
      "" -> "attachment"
      path -> Path.basename(path)
    end
  end

  defp service_id(url) do
    with %URI{query: query} when is_binary(query) <- URI.parse(url),
         %{"service_id" => value} <- URI.decode_query(query),
         {service_id, ""} when service_id > 0 <- Integer.parse(value) do
      {:ok, service_id}
    else
      _other -> :error
    end
  end
end
