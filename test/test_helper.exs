defmodule LawnBot.TestReqStub do
  @moduledoc false

  # (for synchronous calls) or in persistent_term (for calls made from tasks).
  # A Req adapter used in tests. Stubs can be registered in the process dictionary

  @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(request) do
    path = request.url.path
    stub = :persistent_term.get({__MODULE__, path}, nil) || Process.get({__MODULE__, path})

    case stub do
      fun when is_function(fun, 1) ->
        case fun.(request) do
          %Req.Response{} = response -> {request, response}
          exception -> {request, exception}
        end

      _ ->
        {request, %RuntimeError{message: "unexpected request to #{path}"}}
    end
  end
end

ExUnit.start()
