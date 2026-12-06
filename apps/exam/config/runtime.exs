import Config

if config_env() != :test, do: config(:logger, level: :info)

override = System.get_env("MF_EXAM_CONFIG")
path = override || "/etc/med_fabric/exam.json"

# Runtime configuration is evaluated before the host Logger filter is installed.
# Refuse malformed input with fixed categories rather than exception arguments,
# map contents, credential paths or JSON fragments.
read_file = fn path, message ->
  case is_binary(path) && File.read(path) do
    {:ok, bytes} -> bytes
    _ -> raise message
  end
end

read_json = fn path, message ->
  case path |> read_file.(message) |> Elixir.JSON.decode() do
    {:ok, value} -> value
    _ -> raise message
  end
end

parse_port = fn value, message ->
  parsed =
    cond do
      is_integer(value) -> value
      is_binary(value) -> Integer.parse(value)
      true -> nil
    end

  case parsed do
    number when is_integer(number) and number in 1..65_535 -> number
    {number, ""} when number in 1..65_535 -> number
    _ -> raise message
  end
end

parse_uri = fn value, message ->
  case is_binary(value) && URI.new(value) do
    {:ok, uri} -> uri
    _ -> raise message
  end
end

settings =
  if override || (config_env() != :test and File.regular?(path)) do
    case read_json.(path, "Invalid Exam deployment configuration") do
      %{} = settings -> settings
      _ -> raise "Exam deployment configuration must be a JSON object"
    end
  end

if settings do
  budget = fn key, default, minimum, maximum ->
    value = Map.get(settings, key, default)
    parsed = if is_binary(value), do: Integer.parse(value), else: {value, ""}

    case parsed do
      {number, ""} when is_integer(number) and number >= minimum and number <= maximum -> number
      _ -> raise "Invalid Exam resource budget"
    end
  end

  required = fn key ->
    case settings[key] do
      value when is_binary(value) and value != "" -> value
      _ -> raise "Missing Exam deployment setting"
    end
  end

  secret = fn key ->
    case settings[key <> "_file"] do
      nil ->
        nil

      file ->
        value = file |> read_file.("Unreadable Exam credential") |> String.trim()
        if value == "", do: raise("Empty #{key} credential")
        value
    end
  end

  encounters =
    required.("encounters_file")
    |> read_json.("Invalid encounter configuration")

  unless is_list(encounters) and encounters != [], do: raise("Invalid encounter configuration")

  entries =
    for entry <- encounters, into: %{} do
      {id, patient, clinician} =
        case entry do
          %{"exam" => id, "patient_actor" => patient, "clinician_actor" => clinician} ->
            {id, patient, clinician}

          _ ->
            raise "Invalid encounter configuration"
        end

      unless is_binary(id) and Regex.match?(~r/\A[a-zA-Z0-9-]{1,48}\z/, id) and
               Enum.all?([patient, clinician], &(is_binary(&1) and &1 != "")) and
               patient != clinician do
        raise "Invalid encounter configuration"
      end

      {id, entry}
    end

  unless map_size(entries) == length(encounters),
    do: raise("encounters file must contain a nonempty array with unique exam IDs")

  port = parse_port.(Map.get(settings, "http_port", "4000"), "Invalid Exam HTTP port")
  origin = Map.get(settings, "public_origin", "http://localhost:#{port}")
  uri = parse_uri.(origin, "Invalid Exam public origin")
  local? = uri.scheme == "http" and uri.host in ["localhost", "127.0.0.1"] and uri.port == port

  unless is_binary(uri.host) and (local? or uri.scheme == "https") and
           uri.path in [nil, "", "/"] and is_nil(uri.userinfo) and is_nil(uri.query) and
           is_nil(uri.fragment),
         do: raise("Invalid Exam public origin")

  public_uri = uri

  proxy_secret = secret.("proxy_secret")

  if local? do
    keys = Enum.flat_map(encounters, &[&1["patient_key"], &1["clinician_key"]])

    unless Enum.all?(keys, &(is_binary(&1) and byte_size(&1) >= 32)) and
             length(Enum.uniq(keys)) == length(keys),
           do: raise("Local encounter access keys must be unique and at least 32 bytes long")
  else
    unless is_binary(proxy_secret) and byte_size(proxy_secret) >= 32,
      do:
        raise(
          "HTTPS operation requires a proxy secret and an authenticating loopback reverse proxy"
        )
  end

  turn_urls = Map.get(settings, "turn_urls", "")
  unless is_binary(turn_urls), do: raise("Invalid Exam TURN URLs")

  urls =
    turn_urls
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)

  unless Enum.all?(urls, &Regex.match?(~r/\Aturns?:[^\s,]+\z/, &1)),
    do: raise("turn_urls must contain turn: or turns: URLs")

  turn_secret = secret.("turn_secret")
  relay? = settings["relay_only"] in [true, "1"]

  if (relay? or urls != []) and
       (urls == [] or !is_binary(turn_secret) or byte_size(turn_secret) < 32),
     do: raise("TURN requires URLs and a secret of at least 32 bytes")

  cert = settings["device_tls_certfile"]
  key = settings["device_tls_keyfile"]
  if is_nil(cert) != is_nil(key), do: raise("Configure both device TLS certificate and key")

  if cert do
    unless is_binary(cert) and is_binary(key), do: raise("Invalid Exam device TLS paths")
    address = Map.get(settings, "device_bind_ip", "127.0.0.1")

    bind_ip =
      case is_binary(address) && :inet.parse_address(String.to_charlist(address)) do
        {:ok, parsed} -> parsed
        _ -> raise "Invalid Exam device bind address"
      end

    tls_port =
      parse_port.(
        Map.get(settings, "device_tls_port", "4443"),
        "Invalid Exam device TLS port"
      )

    config :mf_exam, MedFabric.ExamWeb.Endpoint,
      https: [
        ip: bind_ip,
        port: tls_port,
        certfile: cert,
        keyfile: key
      ]
  end

  if sidecar = settings["preview_url"] do
    uri = parse_uri.(sidecar, "Invalid Preview feed URL")

    unless uri.scheme == "http" and uri.host in ["127.0.0.1", "localhost"],
      do: raise("Invalid Preview feed URL")

    preview_secret =
      required.("preview_credential_file")
      |> read_file.("Unreadable Preview credential")
      |> String.trim()

    if byte_size(preview_secret) < 32, do: raise("Preview credential requires at least 32 bytes")

    config :mf_exam, :sidecar, %{
      url: sidecar,
      secret: preview_secret,
      feed_workers: budget.("preview_feed_workers", 4, 1, 8),
      signal_workers: budget.("preview_signal_workers", 2, 1, 4)
    }
  end

  # A key is not a qualification by itself. Operators must provision a key
  # only for a destination-specific audit procedure independently qualified
  # to establish final effect, exact content, uniqueness and no late commit.
  if audit = settings["destination_audit_file"] do
    value = read_json.(audit, "Invalid destination audit configuration")

    unless is_map(value) and is_map(value["authorities"]) and is_list(value["operators"]),
      do: raise("Invalid destination audit configuration")

    operators = value["operators"]

    unless operators != [] and length(operators) <= 64 and
             length(Enum.uniq(operators)) == length(operators) and
             Enum.all?(
               operators,
               &(is_binary(&1) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,96}\z/, &1))
             ),
           do: raise("Invalid destination audit operators")

    authorities =
      Map.new(value["authorities"], fn {destination, authority} ->
        uri = parse_uri.(destination, "Invalid audit destination")

        with true <-
               uri.scheme == "https" and is_binary(uri.host) and is_nil(uri.userinfo) and
                 is_nil(uri.fragment),
             %{"public_key" => encoded, "qualification_ref" => ref} <- authority,
             true <- is_binary(encoded) and is_binary(ref) and byte_size(ref) in 1..256,
             {:ok, key} <- Base.decode64(encoded),
             true <- byte_size(key) == 32 and Base.encode64(key) == encoded do
          {destination, %{public_key: key, qualification_ref: ref}}
        else
          _ -> raise("Invalid destination audit authority")
        end
      end)

    unless map_size(authorities) in 1..64, do: raise("Invalid destination audit authorities")
    config :mf_exam, :destination_audit_authorities, authorities
    config :mf_store, :delivery_settlement_verifier, MedFabric.Exam.DestinationAudit
    config :mf_store, :delivery_settlement_operators, operators
  end

  deployment_uuid = required.("deployment_uuid")

  unless is_binary(deployment_uuid) and
           Regex.match?(
             ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/,
             deployment_uuid
           ),
         do: raise("A valid immutable deployment UUID is required")

  config :mf_exam, :lab, %{
    deployment_uuid: deployment_uuid,
    verification_workers: budget.("verification_workers", 1, 1, 1),
    capture_memory_bytes:
      budget.(
        "capture_memory_bytes",
        2_147_483_648,
        536_870_912,
        68_719_476_736
      ),
    capture_disk_bytes:
      budget.(
        "capture_disk_bytes",
        17_179_869_184,
        536_870_912,
        1_099_511_627_776
      ),
    capture_disk_entries: budget.("capture_disk_entries", 4_000_000, 120_000, 4_000_000),
    public_origin: origin,
    device_enabled: not is_nil(cert),
    encounters: entries,
    local?: local?,
    proxy_secret: if(local?, do: nil, else: proxy_secret),
    turn: %{urls: urls, secret: turn_secret, relay?: relay?},
    database_url: secret.("database_url") || raise("Missing database_url credential"),
    artifact_dir: Path.expand(required.("artifact_dir"))
  }

  # The Weld application bootstrap can apply runtime endpoint options
  # independently of the static configuration.
  config :mf_exam, MedFabric.ExamWeb.Endpoint,
    adapter: Bandit.PhoenixAdapter,
    render_errors: [formats: [html: MedFabric.ExamWeb.ErrorHTML], layout: false],
    pubsub_server: MedFabric.Exam.PubSub,
    live_view: [signing_salt: "med_fabric_exam_lv_salt"],
    server: true,
    check_origin: if(local?, do: ["//localhost:#{port}", "//127.0.0.1:#{port}"], else: [origin]),
    url: [scheme: public_uri.scheme, host: public_uri.host, port: public_uri.port],
    http: [ip: {127, 0, 0, 1}, port: port],
    secret_key_base:
      secret.("secret_key_base") ||
        raise("Missing secret_key_base credential")
end
