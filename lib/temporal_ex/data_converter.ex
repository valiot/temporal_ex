defmodule TemporalEx.DataConverter do
  @moduledoc """
  Behaviour for encoding/decoding Elixir terms to/from Temporal payloads.

  The data converter is responsible for serializing workflow arguments,
  results, and other data that flows through Temporal. Implementations
  must handle arbitrary Elixir terms and produce binary data with
  encoding metadata.

  Search attributes do not go through it: Temporal has to read them, so they
  are always JSON.

  The default implementation is `TemporalEx.DataConverter.Json`.
  """

  @type encoding :: String.t()
  @type metadata :: %{String.t() => String.t()}

  @doc """
  Returns the encoding identifier (e.g., `"json/plain"`).

  The library does not call it. It is for `c:encode/1` to put in the metadata.
  """
  @callback encoding() :: encoding()

  @doc """
  Encodes an Elixir term into a binary with metadata.

  The metadata must carry the encoding, e.g. `%{"encoding" => "json/plain"}`:
  workers in every language choose how to decode a payload by it.

  Returns `{:ok, {binary_data, metadata_map}}` or `{:error, reason}`.
  """
  @callback encode(term()) :: {:ok, {binary(), metadata()}} | {:error, term()}

  @doc """
  Decodes binary data back into an Elixir term.

  The metadata map provides encoding hints (e.g., `%{"encoding" => "json/plain"}`).
  """
  @callback decode(binary(), metadata()) :: {:ok, term()} | {:error, term()}
end
