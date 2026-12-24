defmodule TemporalEx.Client.ConnectionTest do
  use ExUnit.Case, async: true

  alias TemporalEx.Client.Connection

  describe "normalize_server_address/1" do
    test "adds https:// for tmprl.cloud domains" do
      assert Connection.normalize_server_address("my-ns.tmprl.cloud:7233") ==
               "https://my-ns.tmprl.cloud:7233"
    end

    test "adds https:// for api.temporal.io domains" do
      assert Connection.normalize_server_address("my-ns.api.temporal.io:7233") ==
               "https://my-ns.api.temporal.io:7233"
    end

    test "does not add prefix for localhost" do
      assert Connection.normalize_server_address("localhost:7233") == "localhost:7233"
    end

    test "does not add prefix for plain IP" do
      assert Connection.normalize_server_address("192.168.1.1:7233") == "192.168.1.1:7233"
    end

    test "preserves existing http:// prefix" do
      assert Connection.normalize_server_address("http://localhost:7233") ==
               "http://localhost:7233"
    end

    test "a scheme in upper case is the same scheme" do
      assert Connection.normalize_server_address("HTTPS://custom:7233") == "https://custom:7233"
      assert Connection.normalize_server_address("HTTP://custom:7233") == "http://custom:7233"
    end

    test "preserves existing https:// prefix" do
      assert Connection.normalize_server_address("https://custom.host:7233") ==
               "https://custom.host:7233"
    end
  end

  describe "authorization_from_api_key/1" do
    test "returns nil for nil" do
      assert Connection.authorization_from_api_key(nil) == nil
    end

    test "returns nil for empty string" do
      assert Connection.authorization_from_api_key("") == nil
    end

    test "wraps plain key with Bearer prefix" do
      assert Connection.authorization_from_api_key("my-key") == "Bearer my-key"
    end

    test "preserves existing Bearer prefix" do
      assert Connection.authorization_from_api_key("Bearer my-key") == "Bearer my-key"
    end
  end

  describe "request_metadata/2" do
    test "builds metadata with both namespace and authorization" do
      metadata = Connection.request_metadata("my-ns", "Bearer token")

      assert metadata == %{
               "temporal-namespace" => "my-ns",
               "authorization" => "Bearer token"
             }
    end

    test "omits nil values" do
      metadata = Connection.request_metadata(nil, "Bearer token")
      assert metadata == %{"authorization" => "Bearer token"}
    end

    test "omits empty string values" do
      metadata = Connection.request_metadata("", nil)
      assert metadata == %{}
    end

    test "returns empty map when both nil" do
      assert Connection.request_metadata(nil, nil) == %{}
    end
  end

  describe "resolve_client_mtls_files/1" do
    test "returns nils when no mTLS config present" do
      assert {nil, nil, []} = Connection.resolve_client_mtls_files(%{})
    end

    test "writes temp files when both cert and key provided" do
      cert_b64 = Base.encode64("-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----")
      key_b64 = Base.encode64("-----BEGIN PRIVATE KEY-----\ntest\n-----END PRIVATE KEY-----")

      config = %{client_cert_pem_b64: cert_b64, client_key_pem_b64: key_b64}
      {cert_path, key_path, temp_files} = Connection.resolve_client_mtls_files(config)

      assert is_binary(cert_path)
      assert is_binary(key_path)
      assert length(temp_files) == 2
      assert File.exists?(cert_path)
      assert File.exists?(key_path)

      for path <- [cert_path, key_path] do
        assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      end

      # Cleanup
      Connection.cleanup_temp_pem_files(temp_files)
      refute File.exists?(cert_path)
      refute File.exists?(key_path)
    end

    test "temp names survive leftover files from a prior crashed boot (restart safety)" do
      cert_b64 = Base.encode64("-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----")
      key_b64 = Base.encode64("-----BEGIN PRIVATE KEY-----\ntest\n-----END PRIVATE KEY-----")
      config = %{client_cert_pem_b64: cert_b64, client_key_pem_b64: key_b64}

      # Simulate residue from a boot that wrote PEMs and crashed before
      # cleanup, under the OLD `<prefix>-<os_pid>-<counter>` naming. With a
      # persisted temp dir this is exactly the residue that triggers the loop.
      leftovers =
        for prefix <- ["temporal-client-cert", "temporal-client-key"], n <- 1..20 do
          path = Path.join(System.tmp_dir!(), "#{prefix}-#{:os.getpid()}-#{n}.pem")
          File.write!(path, "stale")
          path
        end

      try do
        paths =
          for _ <- 1..25 do
            {cert_path, key_path, temp_files} = Connection.resolve_client_mtls_files(config)

            try do
              assert File.exists?(cert_path)
              assert File.exists?(key_path)
              [cert_path, key_path]
            after
              # Always drop this iteration's files, even if an assertion above
              # raises, so a failing run can't leave residue in the temp dir.
              Connection.cleanup_temp_pem_files(temp_files)
            end
          end
          |> List.flatten()

        # No collision with the residue or across calls: every name is fresh.
        assert length(Enum.uniq(paths)) == length(paths)

        # The suffix is 16 bytes of strong randomness, not the pid+counter
        # that repeats across restarts. Decoding pins the fix: the old
        # `<pid>-<n>` suffix is not valid base64url of 16 bytes.
        for path <- paths do
          suffix =
            path
            |> Path.basename()
            |> String.replace(~r/^temporal-client-(cert|key)-/, "")
            |> String.replace_suffix(".pem", "")

          assert {:ok, bytes} = Base.url_decode64(suffix, padding: false)
          assert byte_size(bytes) == 16
        end
      after
        Enum.each(leftovers, &File.rm/1)
      end
    end

    test "raises when only cert is provided" do
      cert_b64 = Base.encode64("cert-data")
      config = %{client_cert_pem_b64: cert_b64}

      assert_raise ArgumentError, ~r/both :client_cert_pem_b64 and :client_key_pem_b64/, fn ->
        Connection.resolve_client_mtls_files(config)
      end
    end

    test "raises when only key is provided" do
      key_b64 = Base.encode64("key-data")
      config = %{client_key_pem_b64: key_b64}

      assert_raise ArgumentError, ~r/both :client_cert_pem_b64 and :client_key_pem_b64/, fn ->
        Connection.resolve_client_mtls_files(config)
      end
    end

    test "accepts plain PEM cert and PKCS#8 key as-is" do
      {cert_pem, key_pem} = real_pem_pair()
      config = %{client_cert_pem_b64: cert_pem, client_key_pem_b64: key_pem}

      {cert_path, key_path, temp_files} = Connection.resolve_client_mtls_files(config)

      assert File.read!(cert_path) == String.trim(cert_pem)
      assert File.read!(key_path) == String.trim(key_pem)
      assert [{:Certificate, _, _}] = :public_key.pem_decode(File.read!(cert_path))
      assert [{:PrivateKeyInfo, _, _}] = :public_key.pem_decode(File.read!(key_path))
      Connection.cleanup_temp_pem_files(temp_files)
    end

    test "trims surrounding whitespace from plain PEM" do
      {cert_pem, key_pem} = real_pem_pair()

      config = %{
        client_cert_pem_b64: "  \n" <> cert_pem <> "\n\n",
        client_key_pem_b64: "\t" <> key_pem
      }

      {cert_path, key_path, temp_files} = Connection.resolve_client_mtls_files(config)

      assert File.read!(cert_path) == String.trim(cert_pem)
      assert File.read!(key_path) == String.trim(key_pem)
      Connection.cleanup_temp_pem_files(temp_files)
    end

    test "base64 PEM still decodes byte for byte" do
      {cert_pem, key_pem} = real_pem_pair()

      config = %{
        client_cert_pem_b64: Base.encode64(cert_pem),
        client_key_pem_b64: Base.encode64(key_pem)
      }

      {cert_path, key_path, temp_files} = Connection.resolve_client_mtls_files(config)

      assert File.read!(cert_path) == cert_pem
      assert File.read!(key_path) == key_pem
      Connection.cleanup_temp_pem_files(temp_files)
    end

    test "raises for invalid base64" do
      config = %{client_cert_pem_b64: "!!!invalid!!!", client_key_pem_b64: "also-invalid"}

      assert_raise ArgumentError, ~r/must be plain PEM .* or base64-encoded PEM/, fn ->
        Connection.resolve_client_mtls_files(config)
      end
    end
  end

  describe "format_connect_error/1" do
    # Erlang's own error quotes the bytes it could not decode.
    test "explains a key that Erlang cannot parse without quoting it" do
      {cert_pem, _key_pem} = real_pem_pair()
      ec_key = :public_key.generate_key({:namedCurve, :secp256r1})
      der = :public_key.der_encode(:ECPrivateKey, ec_key)

      # An EC key under the header of a PKCS#8 one.
      key_pem =
        "-----BEGIN PRIVATE KEY-----\n#{Base.encode64(der)}\n-----END PRIVATE KEY-----"

      # Accepts the TCP connection, which is as far as the client gets.
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      server = "https://127.0.0.1:#{port}"

      {opts, temp_files} =
        Connection.grpc_connect_opts(server, %{
          client_cert_pem_b64: cert_pem,
          client_key_pem_b64: key_pem
        })

      {:error, reason} = GRPC.Stub.connect(server, opts)
      message = Connection.format_connect_error(reason)

      assert message =~ "ASN.1 parse failure in :keyfile"
      assert message =~ "Regenerate"

      secret = ec_key |> elem(2) |> :binary.bin_to_list() |> Enum.join(", ")
      assert inspect(reason, limit: :infinity) =~ secret
      refute message =~ secret

      Connection.cleanup_temp_pem_files(temp_files)
    end

    test "does not blame the client certificate for a broken CA file" do
      reason = {:down, {:shutdown, {:options, {:cacertfile, ~c"/ca.pem", {:error, {:asn1, :x}}}}}}
      message = Connection.format_connect_error(reason)

      assert message =~ ":cacertfile"
      refute message =~ "client certificate"
    end

    test "formats generic errors" do
      result = Connection.format_connect_error(:timeout)
      assert result == "Temporal connection error: :timeout"
    end
  end

  describe "grpc_connect_opts/2" do
    test "returns base opts with no TLS" do
      {opts, temp_files} = Connection.grpc_connect_opts("localhost:7233", %{})
      assert temp_files == []
      assert Keyword.has_key?(opts, :adapter_opts)
    end

    test "verifies an https server against the CA file, or the bundled CAs" do
      server = "https://cloud.temporal.io:7233"

      {opts, _temp_files} = Connection.grpc_connect_opts(server, %{})
      assert opts[:cred].ssl[:verify] == :verify_peer
      assert opts[:cred].ssl[:cacertfile] == CAStore.file_path()

      {opts, _temp_files} = Connection.grpc_connect_opts(server, %{ca_cert_file: __ENV__.file})
      assert opts[:cred].ssl[:verify] == :verify_peer
      assert opts[:cred].ssl[:cacertfile] == __ENV__.file
    end

    test "a client certificate turns TLS on for a target without https" do
      config = %{
        client_cert_pem_b64: Base.encode64("cert"),
        client_key_pem_b64: Base.encode64("key")
      }

      {opts, [cert_path, key_path]} = Connection.grpc_connect_opts("temporal:7233", config)

      assert opts[:cred].ssl[:verify] == :verify_peer
      assert opts[:cred].ssl[:certfile] == cert_path
      assert opts[:cred].ssl[:keyfile] == key_path
      Connection.cleanup_temp_pem_files([cert_path, key_path])
    end

    test "a CA certificate turns TLS on for a target without https" do
      for path <- [CAStore.file_path(), to_charlist(CAStore.file_path())] do
        {opts, []} = Connection.grpc_connect_opts("temporal:7233", %{ca_cert_file: path})

        assert opts[:cred].ssl[:verify] == :verify_peer
        assert opts[:cred].ssl[:cacertfile] == path
      end
    end

    test "blank TLS values leave TLS off" do
      for blank <- [nil, "", "\n"], server <- ["temporal:7233", "http://temporal:7233"] do
        config = %{client_cert_pem_b64: blank, client_key_pem_b64: blank, ca_cert_file: blank}

        assert {[adapter_opts: _], []} = Connection.grpc_connect_opts(server, config)
      end
    end

    # grpc's backoff would wait two minutes before a first retry, and gun would
    # hold requests for that long instead of refusing them.
    test "leaves reconnecting to the client, unless told otherwise" do
      {opts, _} = Connection.grpc_connect_opts("localhost:7233", %{})
      assert opts[:adapter_opts][:retry] == 0

      {opts, _} = Connection.grpc_connect_opts("localhost:7233", %{adapter_opts: [retry: 100]})
      assert opts[:adapter_opts][:retry] == 100
    end

    # gun's own default is to wait forever, in a process that nobody stops.
    test "limits every step of a connect to the time grpc waits for it" do
      for {caller_opts, timeout} <- [{[], 5_000}, {[await_timeout: 9_000], 9_000}] do
        {opts, _} = Connection.grpc_connect_opts("temporal:7233", %{adapter_opts: caller_opts})

        for step <- [:domain_lookup_timeout, :connect_timeout, :tls_handshake_timeout] do
          assert {step, opts[:adapter_opts][step]} == {step, timeout}
        end
      end
    end

    test "lets a long poll finish on a connection that the server recycles" do
      {opts, _} = Connection.grpc_connect_opts("localhost:7233", %{})
      longest_poll = 20_000

      assert opts[:adapter_opts][:http2_opts].closing_timeout > longest_poll
    end

    test "turns on HTTP/2 keepalive that closes a connection with an unanswered ping" do
      {opts, _} = Connection.grpc_connect_opts("localhost:7233", %{})

      assert %{keepalive: 30_000, keepalive_tolerance: 1} = opts[:adapter_opts][:http2_opts]
    end

    test "merges caller http2_opts over the keepalive defaults" do
      {opts, _} =
        Connection.grpc_connect_opts("localhost:7233", %{
          adapter_opts: [http2_opts: [keepalive: 10_000, max_frame_size_received: 32_768]]
        })

      assert %{keepalive: 10_000, keepalive_tolerance: 1, max_frame_size_received: 32_768} =
               opts[:adapter_opts][:http2_opts]
    end
  end

  describe "cleanup_temp_pem_files/1" do
    test "removes files" do
      path =
        Path.join(System.tmp_dir!(), "test-cleanup-#{System.unique_integer([:positive])}.pem")

      File.write!(path, "test")
      assert File.exists?(path)

      Connection.cleanup_temp_pem_files([path])
      refute File.exists?(path)
    end

    test "a file that is already gone is not an error" do
      assert :ok = Connection.cleanup_temp_pem_files(["/nowhere/gone.pem"])
    end
  end

  # A self-signed cert and its PKCS#8 key, as cert-manager writes them to a TLS Secret.
  defp real_pem_pair do
    %{cert: cert_der, key: key} =
      :public_key.pkix_test_root_cert(~c"temporal-client", [{:key, {:rsa, 2048, 65_537}}])

    cert_pem = :public_key.pem_encode([{:Certificate, cert_der, :not_encrypted}])
    key_pem = :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])
    {cert_pem, key_pem}
  end
end
