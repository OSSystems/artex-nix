# The Playwright pins of an ARTEX Dockerfile, read as ARTEX's
# server/playwright_pins_test.go (v0.7.3.1) reads them:
#   jq -r --arg ref <tag> --rawfile dockerfile <Dockerfile> -f pins.jq <pins.json>

def release: test("^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$");
def parts: split(".") | map(tonumber);
def refuse(message): "ARTEX \($ref): \(message)\n" | halt_error(1);

.chromiumFloor as $chromiumFloor
| [
    .pins
    | to_entries[]
    | .key as $attribute
    | .value as {$arg, $floor}
    | [$dockerfile | split("\n")[] | capture("^ARG " + $arg + "=(?<version>\\S+)\\s*$").version]
    | unique
    | if length != 1 or (.[0] | release | not) then
        refuse("expected one exact ARG \($arg) in the Dockerfile, found '\(join("', '"))'")
      elif (.[0] | parts) < ($floor | parts) then
        refuse("ARG \($arg)=\(.[0]) bundles Chromium older than \($chromiumFloor); need \($floor) or later")
      else
        "\($attribute) \(.[0])"
      end
  ]
| .[]
