defmodule TemporalEx.Converter.Payload do
  @moduledoc """
  Converts between Elixir terms and Temporal `Payload`/`Payloads` protobuf structs.
  """

  alias Temporal.Api.Common.V1, as: Proto

  @doc """
  Encodes a list of Elixir terms into a `Temporal.Api.Common.V1.Payloads` struct.
  """
  @spec encode([term()], module()) :: Proto.Payloads.t()
  def encode(terms, converter) when is_list(terms) do
    payloads = Enum.map(terms, &encode_single(&1, converter))
    %Temporal.Api.Common.V1.Payloads{payloads: payloads}
  end

  @doc """
  Encodes a single Elixir term into a `Temporal.Api.Common.V1.Payload` struct.
  """
  @spec encode_single(term(), module()) :: Proto.Payload.t()
  def encode_single(term, converter) do
    {:ok, {data, metadata}} = converter.encode(term)

    %Temporal.Api.Common.V1.Payload{
      metadata: metadata,
      data: data
    }
  end

  @doc """
  Decodes a `Temporal.Api.Common.V1.Payloads` struct into a list of Elixir terms.

  Raises when the converter cannot decode one of them; see `safe_decode/2`.
  """
  @spec decode(Proto.Payloads.t() | nil, module()) :: [term()]
  def decode(%Temporal.Api.Common.V1.Payloads{payloads: payloads}, converter)
      when is_list(payloads) do
    Enum.map(payloads, &decode_single(&1, converter))
  end

  def decode(nil, _converter), do: []

  @doc """
  Like `decode/2`, but returns `{:ok, terms}`, or the converter's
  `{:error, reason}` for the first payload it cannot decode.
  """
  @spec safe_decode(Proto.Payloads.t() | nil, module()) :: {:ok, [term()]} | {:error, term()}
  def safe_decode(nil, _converter), do: {:ok, []}
  def safe_decode(%Proto.Payloads{payloads: []}, _converter), do: {:ok, []}

  def safe_decode(%Proto.Payloads{payloads: [payload | rest]}, converter) do
    with {:ok, term} <- converter.decode(payload.data, payload.metadata),
         {:ok, terms} <- safe_decode(%Proto.Payloads{payloads: rest}, converter) do
      {:ok, [term | terms]}
    end
  end

  @doc """
  Decodes a single `Temporal.Api.Common.V1.Payload` struct into an Elixir term.
  """
  @spec decode_single(Proto.Payload.t(), module()) :: term()
  def decode_single(%Temporal.Api.Common.V1.Payload{data: data, metadata: metadata}, converter) do
    {:ok, term} = converter.decode(data, metadata)
    term
  end
end
