class Sparknest < Formula
  desc "RDMA distributed filesystem with explicit placement, built for model caches"
  homepage "https://github.com/tpurtell/sparknest"
  url "https://github.com/tpurtell/sparknest/releases/download/v0.10.0/sparknest-0.10.0.tar.gz"
  sha256 "1ede5043ed017f5a80c530a292ddf83d9ca5c073b6b47ade522e5a03c97b4f51"
  license any_of: ["MIT", "Apache-2.0"]

  bottle do
    root_url "https://github.com/tpurtell/local-ai-tap/releases/download/bottles-20261213-1"
    sha256 cellar: :any, arm64_linux:  "232796d1f378977bbe32db6ed967e0f25d1335e30038c182f231f99c0b47b6e1"
    sha256 cellar: :any, x86_64_linux: "53472d4ea212493679f173e027ecc489d454b641322519e03ca9f6ebccd087ff"
  end

  depends_on "rust" => :build
  depends_on :linux
  depends_on "tpurtell/local-ai/rdma-core"

  conflicts_with "nest", because: "both install a `nest` executable"

  def install
    # One target directory so the daemon and the CLI share compiled crates.
    ENV["CARGO_TARGET_DIR"] = buildpath/"target"
    system "cargo", "install", *std_cargo_args(path: "crates/sparknestd")
    system "cargo", "install", *std_cargo_args(path: "crates/nest-cli")
    pkgshare.install "packaging/config", "packaging/systemd"
    # Benchmark helper: the wrapper installs the setuid binary itself (with
    # sudo, once per host; Homebrew cannot install setuid root files).
    bin.install "tools/drop-page-cache/sparknest-drop-page-cache"
    (libexec/"sparknest").install "tools/drop-page-cache/drop-page-cache.c"
    # Installs a sudoers rule for exactly `systemctl restart sparknestd@CLUSTER`.
    bin.install "tools/allow-restart/sparknest-allow-restart"
    # Hugging Face downloads: sparknestd runs it with the `hf` command's Python.
    (libexec/"sparknest").install "tools/hf-fetch/sparknest-hf-fetch"
    bin.install "tools/rdma-counters/sparknest-rdma-counters"
    # Turns on the 10G standby (ADR-057) in node.toml, after the upgrade.
    bin.install "tools/lan-standby/sparknest-add-lan-standby"
    # Tunes the host's RoCE NICs for SparkNest's fabric class (docs/LOSSLESS.md).
    bin.install "tools/fabric-qos/sparknest-fabric-qos"
    pkgshare.install "tools/fabric-qos/sparknest-qos.rsc", "tools/fabric-qos/sparknest-qos-rollback.rsc"
    inreplace pkgshare.glob("systemd/*.service"), "@BIN_DIR@", opt_bin
    doc.install "README.md", "docs/INSTALL.md", "docs/LOSSLESS.md"
  end

  def caveats
    <<~EOS
      Mounting needs the system FUSE 3 package (fusermount3), e.g.
        sudo apt install fuse3
      For cold-cache benchmarks (`nest drop-caches`), once on each host:
        sparknest-drop-page-cache --install
      To restart the daemon without a password (e.g. from an agent), once on each host:
        sparknest-allow-restart
      Cluster setup, configuration and service units:
        #{doc}/INSTALL.md
        #{pkgshare}
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/nest --version")
    assert_match version.to_s, shell_output("#{bin}/sparknestd --version")
    assert_match "Usage: sparknest-drop-page-cache", shell_output("#{bin}/sparknest-drop-page-cache --help")
    assert_match "restart sparknestd@", shell_output("#{bin}/sparknest-allow-restart --help")
    assert_path_exists libexec/"sparknest/sparknest-hf-fetch"
    assert_match "RDMA counters", shell_output("#{bin}/sparknest-rdma-counters --help")
    assert_match "standby", shell_output("#{bin}/sparknest-add-lan-standby --help")
    assert_match "fabric class", shell_output("#{bin}/sparknest-fabric-qos --help")

    # A one-node cluster over TCP without a mount: import, offload to an
    # archive store, snapshot the metadata, then rebuild the tree offline.
    port = free_port
    (testpath/"state").mkpath
    (testpath/"archive").mkpath
    (testpath/"secret").write("0123456789abcdef0123456789abcdef")
    (testpath/"node.toml").write <<~TOML
      [node]
      id = 1
      name = "solo"
      state_dir = "#{testpath}/state"
      listen = "127.0.0.1:#{port}"

      [cluster]
      name = "test"
      secret_file = "#{testpath}/secret"
      members = [{ id = 1, name = "solo", addr = "127.0.0.1:#{port}" }]

      [fabric]
      mode = "tcp"
    TOML
    system bin/"sparknestd", "--config", testpath/"node.toml", "--check"
    (testpath/"src/models/demo").mkpath
    (testpath/"src/models/demo/config.json").write "hello sparknest\n"

    sock = testpath/"state/api.sock"
    pid = spawn bin/"sparknestd", "--config", testpath/"node.toml", "--bootstrap",
                [:out, :err] => (testpath/"daemon.log").to_s
    begin
      60.times do
        break if sock.exist? && quiet_system(bin/"nest", "--socket", sock, "status")

        sleep 0.5
      end
      nest = [bin/"nest", "--socket", sock]
      system(*nest, "import", "--wait", testpath/"src/models", "/models")
      assert_match "config.json", shell_output("#{nest.join(" ")} ls /models/demo")
      system(*nest, "store", "add", "archive", testpath/"archive", "--gateways", "solo")
      system(*nest, "offload", "/models", "--store", "archive", "--wait")
      system(*nest, "backup", "meta", "--store", "archive")
    ensure
      Process.kill("INT", pid)
      Process.wait(pid)
    end
    snapshot = Dir[testpath/"archive/meta/*.sqlite"].first
    system bin/"sparknestd", "export", "--meta", snapshot, "--objects", testpath/"archive", "--out", testpath/"out"
    assert_equal "hello sparknest\n", (testpath/"out/models/demo/config.json").read
  end
end
