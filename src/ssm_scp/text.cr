def new_token : String
  "#{SENTINEL_PFX}#{Random::Secure.hex(12)}"
end

# Invalid UTF-8 (remote output is arbitrary bytes) would make Regex raise,
# so scrub before matching.
def strip_ansi(s : String) : String
  s.scrub.gsub(ANSI_RE, "").gsub("\r\n", "\n").gsub("\r", "\n")
end

def shell_escape(s : String) : String
  return "~" if s == "~"
  s.starts_with?("~/") ? "~/" + shell_escape(s[2..]) : "'" + s.gsub("'", "'\\''") + "'"
end

# True if `rsync --version` output indicates rsync >= 3.2.0 (zstd support).
def rsync_zstd_capable?(version_output : String) : Bool
  return false unless m = version_output.match(/rsync\s+version\s+(\d+)\.(\d+)/)
  major, minor = m[1].to_i, m[2].to_i
  major > 3 || (major == 3 && minor >= 2)
end

# {major, minor, patch} from `rsync --version` output, or nil (openrsync
# reports "rsync version 2.6.9 compatible", which parses as 2.6.9).
def rsync_version(version_output : String) : {Int32, Int32, Int32}?
  return unless m = version_output.match(/rsync\s+version\s+(\d+)\.(\d+)(?:\.(\d+))?/)
  {m[1].to_i, m[2].to_i, (m[3]? || "0").to_i}
end

# True if RSYNC_OLD_ARGS turns on rsync's --old-args (any value but empty
# or "0").
def rsync_old_args_env?(value : String? = ENV["RSYNC_OLD_ARGS"]?) : Bool
  !value.nil? && !value.empty? && value != "0"
end

# Whether an rsync command line turns --old-args on (true) or off (false);
# nil when it says neither.  The last of `--old-args`/`--no-old-args` wins.
def rsync_old_args_flag(argv : Array(String)) : Bool?
  argv.reverse_each do |word|
    return true if word == "--old-args"
    return false if word == "--no-old-args"
  end
  nil
end

# rsync with --old-args on (the flag, or RSYNC_OLD_ARGS when the command line
# does not say).  ssm-scp refuses it: at level 1 rsync >= 3.2.4 escapes the
# option words but not the file names, and ssm-scp does not mimic that.
def rsync_old_args?(argv : Array(String), env : String? = ENV["RSYNC_OLD_ARGS"]?) : Bool
  flag = rsync_old_args_flag(argv)
  flag.nil? ? rsync_old_args_env?(env) : flag
end

# True if this rsync backslash-escapes the remote-shell args it sends
# (rsync >= 3.2.4; --old-args is refused separately, see rsync_old_args?).
# Unknown output (nil) counts as modern: rsync is then not one we can ask.
def rsync_escapes_args?(version_output : String?) : Bool
  return true if version_output.nil?
  return false unless v = rsync_version(version_output)
  (v <=> {3, 2, 4}) >= 0
end
