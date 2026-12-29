defmodule TemporalEx.DataConverter.Json do
  @moduledoc """
  Default JSON data converter using Jason.

  Encodes Elixir terms as `"json/plain"` payloads. Decodes JSON binaries
  back into Elixir maps/lists/scalars.

  Also decodes what the official SDKs send instead of JSON for two kinds of
  value: `"binary/null"` (a Python `None`, a Go `nil`) becomes `nil`, and
  `"binary/plain"` (raw bytes) stays the binary it is.
  """

  @behaviour TemporalEx.DataConverter

  @encoding "json/plain"

  @impl true
  def encoding, do: @encoding

  @impl true
  def encode(term) do
    case Jason.encode(term) do
      {:ok, json} ->
        {:ok, {json, %{"encoding" => @encoding}}}

      {:error, reason} ->
        {:error, {:encode_failed, reason}}
    end
  end

  @impl true
  def decode(_binary, %{"encoding" => "binary/null"}), do: {:ok, nil}
  def decode(binary, %{"encoding" => "binary/plain"}), do: {:ok, binary}

  def decode(binary, _metadata) when is_binary(binary) do
    case Jason.decode(binary) do
      {:ok, term} -> {:ok, term}
      {:error, reason} -> {:error, {:decode_failed, reason}}
    end
  end
end
