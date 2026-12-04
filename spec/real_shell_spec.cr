require "./spec_helper"
require "socket"

# Starts `shell` on pipes through SsmScp.start_session, as `aws ssm
# start-session` runs the remote shell for ssm-scp.  A shell with readline
# (the default for `bash -i`) echoes typed input itself, which is why every
# snippet prints its rc via printf from separate words (the echo cannot
# contain token+digit).  Returns the session; its writer is what is typed.
private def start_shell(shell : String, args : Array(String), env : Hash(String, String), chdir : String)
  vars = {"PS1" => "$ ", "TERM" => "dumb"}.merge(env).map { |key, value| "#{key}=#{value}" }
  SsmScp.start_session(["-c", "cd \"$1\" && shift && exec env \"$@\"", "sh", chdir] + vars + [shell] + args, "/bin/sh")
end

# The whole of phase 1 against a local shell on a PTY, through the real helpers:
# preflight, check, byte-safe command transport and the authenticated listener.
private def phase1_roundtrip(shell : String, args : Array(String)) : Nil
  python = Process.find_executable("python3")
  pending!("python3 not found") unless python
  # The shell starts in "/" with HOME set to dir, like an SSM shell that does
  # not start in the home directory.
  dir = Path[File.join(Dir.tempdir, "ssm-scp-spec-#{Random::Secure.hex(6)}")]
  Dir.mkdir_p(dir)
  session = start_shell(shell, args, {"HOME" => dir.to_s}, "/")
  master = session.reader
  proc = session.proc
  ports = [] of Int32
  begin
    ok, shown = wait_for_prompt(master, 5.0)
    ok.should be_true, "no prompt, got: #{shown.inspect}"

    begin
      write_script(dir / "rsync", "exit 0")
      session.writer.print("export PATH=#{dir}:$PATH\n")
      tok = new_token
      session.writer.print(SsmScp::Remote.preflight_command(tok))
      read_until_sentinel(master, tok, 5.0).should eq 0

      # `cd` in the preflight: the shell is in $HOME afterwards.
      File.write(dir / "in-cwd.txt", "x")
      tok_cd = new_token
      SsmScp::Remote.send(session.writer, SsmScp::Remote.wrap(%([ -e in-cwd.txt ]; printf '%s%s\\n' '#{tok_cd}' "$?")))
      read_until_sentinel(master, tok_cd, 5.0).should eq 0

      # check_command: ok, missing (with the path named).
      File.write(dir / "a b", "x")
      tok_chk = new_token
      paths = "#{shell_escape((dir / "a b").to_s)} #{shell_escape((dir / "nope").to_s)}"
      SsmScp::Remote.send(session.writer, SsmScp::Remote.wrap(SsmScp::Remote.check_command(paths, false, tok_chk)))
      rc, failures = read_check_result(master, tok_chk, 5.0)
      rc.should eq 2
      failures.should eq [{2, (dir / "nope").to_s}]

      # Awkward bytes survive the transport: TAB, é, quotes, control bytes.
      awkward = "a\tb é 'q' \"d\" $x `y` \\z \x01\x02\x1b[A end"
      out_file = dir / "awkward.bin"
      tok_w = new_token
      SsmScp::Remote.send(session.writer, SsmScp::Remote.wrap(
        "printf %s #{shell_escape(awkward)} > #{shell_escape(out_file.to_s)}; printf '%s%s\\n' '#{tok_w}' 0"))
      read_until_sentinel(master, tok_w, 5.0).should eq 0
      File.read(out_file).should eq awkward

      # The authenticated listener: auth first, then the data is echoed by `cat`.
      run_tok = new_token
      auth = Random::Secure.hex(16)
      SsmScp::Remote.send(session.writer, SsmScp::Remote.wrap(SsmScp::Remote.listener_command(false, "cat", run_tok, auth)))
      port = read_remote_port(master, 5.0)
      port.should be_a(Int32)
      if port
        ports << port
        sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 3.seconds)
        sock.read_timeout = 5.seconds
        sock.write((auth + "hello\r\n\x00\xff").to_slice)
        sock.close_write
        echoed = IO::Memory.new
        IO.copy(sock, echoed)
        sock.close
        echoed.to_slice.should eq "hello\r\n\x00\xff".to_slice
        read_remote_result(master, run_tok, 5.0).should eq({"", 0})
      end
    ensure
      FileUtils.rm_rf(dir.to_s)
    end
  ensure
    # Release python from accept() (a wrong token ends it), then stop the shell.
    ports.each do |tcp_port|
      TCPSocket.new("127.0.0.1", tcp_port, connect_timeout: 1.second).close
    rescue
      nil
    end
    # Interactive shells ignore SIGTERM, so KILL.
    proc.signal(Signal::KILL) rescue nil
    proc.wait rescue nil
    master.close rescue nil
    session.writer.close rescue nil
  end
end

describe "phase 1 against a local shell on pipes" do
  bash = Process.find_executable("bash")
  dash = File.exists?("/bin/dash") ? "/bin/dash" : Process.find_executable("dash")

  it "works with bash --noediting" do
    pending!("bash not found") unless bash
    phase1_roundtrip(bash.to_s, ["--norc", "--noprofile", "--noediting", "-i"])
  end

  # The real remote shell has readline: a typed tab would complete, and it
  # echoes by itself.  The base64 transport has to cope.
  it "works with bash and readline (as the SSM shell has)" do
    pending!("bash not found") unless bash
    phase1_roundtrip(bash.to_s, ["--norc", "--noprofile", "-i"])
  end

  it "works with an interactive dash (setup steps are non-fatal there)" do
    pending!("dash not found") unless dash
    phase1_roundtrip(dash.to_s, ["-i"])
  end
end

describe "SsmScp.start_session" do
  it "gives the child pipes, not a terminal, for stdin, stdout and stderr" do
    session = SsmScp.start_session(["-c", "[ -t 0 ] || [ -t 1 ] || [ -t 2 ] || echo notty"], "/bin/sh")
    begin
      acc = IO::Memory.new
      10.times do
        acc.write(pty_read_chunk(session.reader, 0.3)) rescue break
        break if acc.to_s.includes?("notty")
      end
      acc.to_s.should contain "notty"
      session.proc.wait
    ensure
      session.reader.close rescue nil
      session.writer.close rescue nil
    end
  end

  it "merges the child's stderr into the same read end, in order" do
    session = SsmScp.start_session(["-c", "echo one; echo two >&2; echo three"], "/bin/sh")
    begin
      acc = IO::Memory.new
      10.times do
        acc.write(pty_read_chunk(session.reader, 0.3)) rescue break
        break if acc.to_s.includes?("three")
      end
      acc.to_s.gsub("\r", "").should eq "one\ntwo\nthree\n"
      session.proc.wait
    ensure
      session.reader.close rescue nil
      session.writer.close rescue nil
    end
  end

  it "passes what is written to the writer on to the child's stdin" do
    session = SsmScp.start_session(["-c", "read line; echo got:$line"], "/bin/sh")
    begin
      session.writer.print "hello\n"
      acc = IO::Memory.new
      10.times do
        acc.write(pty_read_chunk(session.reader, 0.3)) rescue break
        break if acc.to_s.includes?("got:hello")
      end
      acc.to_s.should contain "got:hello"
      session.proc.wait
    ensure
      session.reader.close rescue nil
      session.writer.close rescue nil
    end
  end

  it "sets close-on-exec on both ends, so no later child inherits them" do
    session = SsmScp.start_session(["-c", "cat >/dev/null"], "/bin/sh")
    begin
      {session.reader.fd, session.writer.fd}.each do |descriptor|
        buf = IO::Memory.new
        Process.run("/bin/sh", ["-c", "[ -e /dev/fd/#{descriptor} ] && echo open || echo closed"], output: buf)
        buf.to_s.strip.should eq "closed"
      end
    ensure
      session.writer.close rescue nil # EOF ends `cat`
      session.proc.wait rescue nil
      session.reader.close rescue nil
    end
  end

  it "raises SsmScp::Error when the command cannot be started" do
    expect_raises(SsmScp::Error, /could not start/) { SsmScp.start_session([] of String, "/nonexistent/aws") }
  end

  it "raises 'remote shell closed unexpectedly' when reading after the child has exited" do
    session = SsmScp.start_session(["-c", "exit 0"], "/bin/sh")
    begin
      session.proc.wait
      expect_raises(SsmScp::Error, "remote shell closed unexpectedly") { pty_read_chunk(session.reader, 1.0) }
    ensure
      session.reader.close rescue nil
      session.writer.close rescue nil
    end
  end

  it "raises SsmScp::Error (not a bare IO::Error) when writing after the child has exited" do
    session = SsmScp.start_session(["-c", "exit 0"], "/bin/sh")
    begin
      session.proc.wait
      expect_raises(SsmScp::Error, "remote shell closed unexpectedly") do
        SsmScp.session_print(session.writer, "hello\n")
      end
      expect_raises(SsmScp::Error, "remote shell closed unexpectedly") do
        SsmScp::Remote.send(session.writer, "a\nb\n", 1.millisecond)
      end
    ensure
      session.reader.close rescue nil
      session.writer.close rescue nil
    end
  end
end

describe "SsmScp.detached" do
  it "wraps the command so ssm-scp re-runs itself with --__setsid" do
    exe = Process.executable_path
    pending!("no executable path") unless exe
    SsmScp.detached("aws", ["ssm", "x"]).should eq({exe, ["--__setsid", "aws", "ssm", "x"]})
  end
end
