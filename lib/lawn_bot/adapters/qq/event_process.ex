defmodule LawnBot.Adapters.QQ.EventProcess do
  @moduledoc ""
  alias LawnBot.Event
  alias LawnBot.Event.Content

  require Logger

  @text 0
  @structured_card 3
  @parallel_message 101
  @history 102
  @reference 103

  @doc "Convert QQ gateway event payload to LawnBot event struct. (`t:LawnBot.Event.t/0`)"
  @spec to_event(map()) :: Event.t()
  def to_event(payload) do
    data = Map.get(payload, "d")
    {message_type, session_type} = extract_event_type(payload)
    message_id = Map.get(data, "id")
    session_id = extract_session_id(data, session_type)
    author_id = extract_author_id(data, session_type)
    content = extract_content(data)

    %Event{
      session_type: session_type,
      session_id: session_id,
      message_type: message_type,
      message_id: message_id,
      author_id: author_id,
      content: content
    }
  end

  @spec extract_event_type(map()) :: {Event.message_type(), Event.session_type()} | {nil, nil}
  defp extract_event_type(%{"t" => "C2C_MESSAGE_CREATE"}), do: {:normal, :c2c}
  defp extract_event_type(%{"t" => "FRIEND_ADD"}), do: {:new_friend, :c2c}
  defp extract_event_type(%{"t" => "FRIEND_DEL"}), do: {:delete_friend, :c2c}
  defp extract_event_type(%{"t" => "GROUP_MESSAGE_CREATE"}), do: {:normal, :group}
  defp extract_event_type(%{"t" => "GROUP_AT_MESSAGE_CREATE"}), do: {:normal, :group}

  defp extract_event_type(%{"t" => type}) do
    Logger.warning("Unknown QQ event type: #{type}")
    {nil, nil}
  end

  @spec extract_session_id(map(), Event.session_type()) :: String.t()
  @spec extract_session_id(map(), nil) :: nil
  defp extract_session_id(data, :c2c), do: data |> Map.get("author") |> Map.get("user_openid")
  defp extract_session_id(data, :group), do: Map.get(data, "group_openid")
  defp extract_session_id(_data, _session_type), do: nil

  @spec extract_author_id(map(), Event.session_type()) :: String.t()
  @spec extract_author_id(map(), nil) :: nil
  defp extract_author_id(data, :c2c), do: data |> Map.get("author") |> Map.get("user_openid")
  defp extract_author_id(data, :group), do: data |> Map.get("author") |> Map.get("member_openid")
  defp extract_author_id(_data, _session_type), do: nil

  @spec extract_content(map()) :: Content.t() | nil
  defp extract_content(%{"message_type" => @text} = data) do
    text = Map.get(data, "content")

    case extract_attachments(data) do
      nil ->
        text

      attachments ->
        %Content{
          text: text,
          attachments: attachments,
          references: nil
        }
    end
  end

  defp extract_content(%{"message_type" => @structured_card}), do: :todo
  defp extract_content(%{"message_type" => @parallel_message}), do: :todo
  defp extract_content(%{"message_type" => @history}), do: :todo

  defp extract_content(%{"message_type" => @reference} = data) do
    text = Map.get(data, "content")
    attachments = extract_attachments(data)

    references =
      case Map.get(data, "msg_elements") do
        nil -> nil
        references -> Enum.map(references, &extract_content/1)
      end

    %Content{
      text: text,
      attachments: attachments,
      references: references
    }
  end

  defp extract_attachments(%{"attachments" => attachments}) when is_list(attachments),
    do:
      Enum.map(attachments, fn attachment ->
        %LawnBot.Attachment{
          filename: Map.get(attachment, "filename"),
          mime_type: Map.get(attachment, "content_type"),
          size: Map.get(attachment, "size"),
          width: Map.get(attachment, "width"),
          height: Map.get(attachment, "height"),
          url: Map.get(attachment, "url")
        }
      end)

  defp extract_attachments(_), do: nil
end
