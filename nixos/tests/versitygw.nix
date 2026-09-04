{ pkgs, ... }:
let
  accessKey = "AKIAIOSFODNN7EXAMPLE";
  secretKey = "wJalrXUtnFEMIK7MDENGbPxRfiCYEXAMPLEKEY";

  rootCredentials = pkgs.writeText "versitygw-root-credentials" ''
    ROOT_ACCESS_KEY_ID=${accessKey}
    ROOT_SECRET_ACCESS_KEY=${secretKey}
  '';

  tls =
    pkgs.runCommand "versitygw-tls"
      {
        nativeBuildInputs = [ pkgs.openssl ];
      }
      ''
        mkdir -p $out
        openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
          -subj '/CN=versitygw test CA' \
          -addext 'basicConstraints=critical,CA:TRUE' \
          -keyout ca-key.pem -out $out/ca.pem

        openssl req -newkey rsa:2048 -nodes \
          -subj '/CN=localhost' -keyout $out/key.pem -out server.csr
        printf 'subjectAltName=DNS:localhost\n' > server.ext
        openssl x509 -req -in server.csr -sha256 -days 365 \
          -CA $out/ca.pem -CAkey ca-key.pem -CAcreateserial \
          -extfile server.ext -out $out/cert.pem
      '';

  root = "/var/lib/versitygw/buckets";
  sidecar = "/var/lib/versitygw/metadata";
in
{
  name = "versitygw";
  meta.maintainers = with pkgs.lib.maintainers; [ johbo ];

  nodes.machine =
    { ... }:
    {
      services.versitygw = {
        enable = true;
        rootCredentialsFile = "${rootCredentials}";
        healthPath = "/health";
        listenAddresses = [ "127.0.0.1:7070" ];
        tls = {
          certificateFile = "${tls}/cert.pem";
          keyFile = "${tls}/key.pem";
        };
        posix = {
          rootDirectory = root;
          sidecarDirectory = sidecar;
        };
      };

      security.pki.certificateFiles = [ "${tls}/ca.pem" ];

      systemd.tmpfiles.rules = [
        "d ${root} 0750 versitygw versitygw -"
        "d ${sidecar} 0750 versitygw versitygw -"
      ];

      environment.systemPackages = [
        pkgs.minio-client
        pkgs.curl
      ];
    };

  testScript = ''
    machine.wait_for_unit("versitygw.service")
    machine.wait_for_open_port(7070)

    with subtest("the health endpoint answers without a credential"):
        machine.succeed("curl -sf https://localhost:7070/health")

    with subtest("a certificate makes the port refuse plain HTTP"):
        machine.fail("curl -sf --max-time 5 http://localhost:7070/")

    with subtest("objects land as plain files at their key"):
        machine.succeed(
            "mc alias set gw https://localhost:7070 ${accessKey} ${secretKey} --api s3v4"
        )
        machine.succeed("mc mb gw/test-bucket")
        machine.succeed("echo 'a known line' > /tmp/known.txt")
        machine.succeed("mc cp /tmp/known.txt gw/test-bucket/a/b/known.txt")
        assert "a known line" in machine.succeed(
            "cat ${root}/test-bucket/a/b/known.txt"
        )

    with subtest("metadata goes to the sidecar rather than to extended attributes"):
        machine.succeed("test -n \"$(ls -A ${sidecar})\"")

    with subtest("the unit waits for the backend directories"):
        required = machine.succeed("systemctl show versitygw -p RequiresMountsFor")
        assert "${root}" in required
        assert "${sidecar}" in required

    with subtest("a reload keeps the gateway serving"):
        pid = machine.succeed("systemctl show versitygw -p MainPID --value").strip()
        machine.succeed("systemctl reload versitygw")
        machine.wait_for_unit("versitygw.service")
        assert pid == machine.succeed("systemctl show versitygw -p MainPID --value").strip()
        assert "known.txt" in machine.succeed("mc ls gw/test-bucket/a/b/")

    with subtest("credentials stay out of the process table"):
        cmdline = machine.succeed("tr '\\0' ' ' < /proc/$(systemctl show versitygw -p MainPID --value)/cmdline")
        assert "${secretKey}" not in cmdline
        assert "${accessKey}" not in cmdline
  '';
}
