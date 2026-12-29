defmodule TemporalEx.Client.Connection do
  @moduledoc """
  Builds gRPC connection options, TLS credentials, and request metadata.

  The mTLS certificate and key are passed to `:ssl` as files:
  `resolve_client_mtls_files/1` writes temporary ones, which
  `cleanup_temp_pem_files/1` removes.
  """

  # How long grpc waits for a connection unless `:await_timeout` says otherwise.
  @await_timeout 5_000

  # HTTP/2 PING keepalive, so a connection whose peer stopped answering (a
  # half-open TCP flow after a NAT/LB drop) is closed by gun and the client's
  # reconnect path takes over, instead of every RPC timing out until the OS
  # gives up on the socket. gun pings every `keepalive` ms whether or not RPCs
  # are in flight, and with `keepalive_tolerance: 1` closes the connection when
  # the previous ping is still unacknowledged at the next tick: detection takes
  # 30-60s. gun leaves both off by default, and without a tolerance it pings
  # but never closes.
  #
  # 30s is what Temporal's own SDKs ping at (Go SDK `defaultKeepAliveTime`).
  # Temporal's frontend enforces `frontend.keepAliveMinTime` (10s default),
  # answering pings faster than that with GOAWAY `too_many_pings`, and allows
  # pings without active RPCs (`frontend.keepAlivePermitWithoutStream`, true
  # by default), so 30s stays well clear of both.
  #
  # `closing_timeout` is how long RPCs still running on a connection that the
  # server recycles may take to finish. Temporal's frontend waits 70s for them
  # (`frontend.keepAliveMaxConnectionAgeGrace`); gun's default of 15s would cut
  # off a long poll that the server is still going to answer. gun waits as long
  # when the client disconnects while an RPC is running, and does not ping in the
  # meantime, so a peer that is gone keeps the socket open for that time.
  @http2_opts %{keepalive: 30_000, keepalive_tolerance: 1, closing_timeout: 70_000}

  @doc """
  Normalizes a server address: a scheme in lower case, and `https://` in front of
  known Temporal Cloud domains.

  ## Examples

      iex> normalize_server_address("my-ns.tmprl.cloud:7233")
      "https://my-ns.tmprl.cloud:7233"

      iex> normalize_server_address("localhost:7233")
      "localhost:7233"

      iex> normalize_server_address("https://custom.host:7233")
      "https://custom.host:7233"
  """
  @spec normalize_server_address(String.t()) :: String.t()
  def normalize_server_address(server) when is_binary(server) do
    case String.split(server, "://", parts: 2) do
      [scheme, address] -> String.downcase(scheme) <> "://" <> address
      [address] -> if temporal_cloud?(address), do: "https://" <> address, else: address
    end
  end

  @doc """
  Builds a `GRPC.Credential` for TLS/mTLS, along with a list of
  temporary PEM file paths to clean up on shutdown.

  TLS is on for an `https://` server, and for one without a scheme when `config`
  has a CA certificate or a client certificate and key.

  Returns `{credential | nil, temp_pem_file_paths}`.
  """
  @spec build_credential(String.t(), map()) :: {struct() | nil, [String.t()]}
  def build_credential(server, config) when is_map(config) do
    tls_files? = tls_files?(config)

    # Before the key is written to disk: these can raise, and a client that fails
    # to start never cleans up.
    if tls_files?, do: refuse_http!(server)
    ca_cert_file = resolve_ca_cert_file(config)

    {client_cert_file, client_key_file, temp_pem_files} =
      resolve_client_mtls_files(config)

    credential =
      if tls_server?(server) or tls_files? do
        ssl_opts =
          []
          |> put_ssl_opt(:verify, :verify_peer)
          |> put_ssl_opt(:depth, 99)
          |> put_ssl_opt(:cacertfile, ca_cert_file)
          |> put_ssl_opt(:certfile, client_cert_file)
          |> put_ssl_opt(:keyfile, client_key_file)

        GRPC.Credential.new(ssl: ssl_opts)
      else
        nil
      end

    {credential, temp_pem_files}
  end

  @doc """
  Resolves mTLS client certificate and key from config values.

  Each value is either plain PEM (text starting with `-----BEGIN`, used as-is
  after trimming surrounding whitespace) or base64-encoded PEM.

  Writes decoded PEM data to temporary files and returns their paths.

  Returns `{cert_path | nil, key_path | nil, temp_file_paths}`.
  """
  @spec resolve_client_mtls_files(map()) :: {String.t() | nil, String.t() | nil, [String.t()]}
  def resolve_client_mtls_files(config) when is_map(config) do
    cert_pem = decode_pem_value(Map.get(config, :client_cert_pem_b64), "client_cert")
    key_pem = decode_pem_value(Map.get(config, :client_key_pem_b64), "client_key")

    cond do
      present?(cert_pem) and present?(key_pem) ->
        cert_path = write_temp_pem_file!("temporal-client-cert", cert_pem)
        key_path = write_temp_pem_file!("temporal-client-key", key_pem)
        {cert_path, key_path, [cert_path, key_path]}

      present?(cert_pem) or present?(key_pem) ->
        raise ArgumentError,
              "Temporal mTLS config requires both :client_cert_pem_b64 and :client_key_pem_b64"

      true ->
        {nil, nil, []}
    end
  end

  @doc """
  Builds gRPC request metadata map from namespace and authorization.
  """
  @spec request_metadata(String.t() | nil, String.t() | nil) :: map()
  def request_metadata(namespace, authorization) do
    %{}
    |> maybe_put("temporal-namespace", namespace)
    |> maybe_put("authorization", authorization)
  end

  @doc """
  Converts an API key string to a Bearer authorization header value.
  """
  @spec authorization_from_api_key(String.t() | nil) :: String.t() | nil
  def authorization_from_api_key(nil), do: nil
  def authorization_from_api_key(""), do: nil
  def authorization_from_api_key("Bearer " <> _ = auth), do: auth
  def authorization_from_api_key(api_key) when is_binary(api_key), do: "Bearer " <> api_key

  @doc """
  Builds the gRPC connection options: TLS credential, connect timeouts and
  HTTP/2 settings. The caller's `:adapter_opts` win over the defaults, and its
  `:http2_opts` are merged into them key by key. Its `:await_timeout`, grpc's
  limit for the whole connect, is also the default for each step of it.

  Returns `{connect_opts, temp_pem_file_paths}`.
  """
  @spec grpc_connect_opts(String.t(), map()) :: {keyword(), [String.t()]}
  def grpc_connect_opts(server, config) when is_map(config) do
    caller_opts = Map.get(config, :adapter_opts, [])

    adapter_opts =
      Keyword.get(caller_opts, :await_timeout, @await_timeout)
      |> default_adapter_opts()
      |> Keyword.merge(caller_opts)
      |> Keyword.update(:http2_opts, @http2_opts, &Map.merge(@http2_opts, Map.new(&1)))

    {credential, temp_pem_files} = build_credential(server, config)
    cred_opts = if credential, do: [cred: credential], else: []

    {cred_opts ++ [adapter_opts: adapter_opts], temp_pem_files}
  end

  # `retry: 0`, because gun must not reconnect by itself: grpc and
  # `TemporalEx.Client` already do. Any other value makes gun hold requests on a
  # closing connection instead of refusing them, and grpc's backoff
  # (`GRPC.Client.Adapters.Gun.retry_fun/2`) counts down from 100, so a small
  # number of retries waits about two minutes before the first one.
  #
  # gun waits forever by default in each step of a connect, and a gun process
  # stuck in one outlives the client that gave up on it.
  defp default_adapter_opts(await_timeout) do
    [
      retry: 0,
      domain_lookup_timeout: await_timeout,
      connect_timeout: await_timeout,
      tls_handshake_timeout: await_timeout
    ]
  end

  @doc """
  Removes temporary PEM files created during mTLS setup.
  """
  @spec cleanup_temp_pem_files([String.t()]) :: :ok
  def cleanup_temp_pem_files(paths) when is_list(paths) do
    Enum.each(paths, &File.rm/1)
  end

  @doc """
  Formats a gRPC connection error into a human-readable string.
  """
  @spec format_connect_error(term()) :: String.t()
  # The decoder's error quotes the bytes it could not read. They can be the
  # private key, so they must not get into a message.
  def format_connect_error(
        {:down, {:shutdown, {:options, {file_option, _path, {:error, {:asn1, _}}}}}}
      )
      when file_option in [:certfile, :keyfile] do
    "Temporal connection error: mTLS client certificate/key is not accepted by Erlang TLS " <>
      "(ASN.1 parse failure in :#{file_option}). " <>
      "Regenerate the Temporal client certificate/key pair or use API key auth."
  end

  def format_connect_error(reason) do
    "Temporal connection error: #{inspect(reason)}"
  end

  # Private helpers

  defp temporal_cloud?(address),
    do: String.contains?(address, [".tmprl.cloud", ".api.temporal.io"])

  defp tls_server?(server), do: String.starts_with?(server, "https://")

  defp tls_files?(config) do
    Enum.any?([:ca_cert_file, :client_cert_pem_b64, :client_key_pem_b64], &given(config, &1))
  end

  # A blank value, such as an environment variable with nothing but a newline, is
  # not given. The path can also be a charlist, as Erlang's own functions take it.
  defp given(config, key) do
    value = Map.get(config, key)
    if value != nil and String.trim(to_string(value)) != "", do: value
  end

  # grpc raises for it too, but only when the first RPC connects.
  defp refuse_http!("http://" <> _) do
    raise ArgumentError, "an http:// target is never encrypted, so :tls cannot have certificates"
  end

  defp refuse_http!(_server), do: :ok

  defp resolve_ca_cert_file(config) do
    case given(config, :ca_cert_file) do
      nil ->
        CAStore.file_path()

      path ->
        ensure_file_exists!(path, :ca_cert_file)
        path
    end
  end

  defp decode_pem_value(nil, _label), do: nil
  defp decode_pem_value("", _label), do: nil

  defp decode_pem_value(value, label) when is_binary(value) do
    trimmed = String.trim(value)

    if String.starts_with?(trimmed, "-----BEGIN"),
      do: trimmed,
      else: decode_base64_pem!(value, label)
  end

  defp decode_base64_pem!(value, label) do
    case Base.decode64(value, ignore: :whitespace) do
      {:ok, decoded} ->
        decoded

      :error ->
        raise ArgumentError,
              "Temporal #{label} must be plain PEM (starting with -----BEGIN) or base64-encoded PEM"
    end
  end

  # The name is random because it must be unique across BEAM *restarts*: a
  # container keeps its OS pid and counters start over on each boot, so names
  # built from those collide with the files a crashed boot left behind.
  defp write_temp_pem_file!(prefix, pem) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    path = Path.join(System.tmp_dir!(), "#{prefix}-#{suffix}.pem")

    File.open!(path, [:write, :exclusive, :binary], fn file ->
      # Before the key is in it, not after.
      File.chmod!(path, 0o600)
      IO.binwrite(file, pem)
    end)

    path
  end

  defp ensure_file_exists!(path, key_name) do
    unless File.regular?(path) do
      raise ArgumentError, "Temporal #{key_name} file not found: #{path}"
    end
  end

  defp put_ssl_opt(opts, _key, nil), do: opts
  defp put_ssl_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value) when is_binary(value), do: Map.put(map, key, value)

  defp present?(value) when is_binary(value), do: value != ""
  defp present?(_), do: false
end
