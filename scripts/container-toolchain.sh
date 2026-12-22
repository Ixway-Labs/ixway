#!/bin/sh
# Invoked only inside the container build stage. Never compiles into a host _build.
set -eu

versions=/opt/ixway-toolchain/.tool-versions
expected_otp=$(awk '$1 == "erlang" {print $2}' "$versions")
elixir_pin=$(awk '$1 == "elixir" {print $2}' "$versions")
expected_elixir=${elixir_pin%-otp-*}
if [ "${elixir_pin##*-otp-}" != "${expected_otp%%.*}" ]; then
  echo "The Elixir OTP suffix must match .tool-versions' Erlang major" >&2
  exit 1
fi
revision=${1:?Pass the pinned Elixir source commit}

case "$revision" in
  *[!0-9a-f]*|'') echo "Elixir revision must be a full commit hash" >&2; exit 1 ;;
esac
[ "${#revision}" -eq 40 ]

actual_otp=$(erl -noshell -eval \
  '{ok, V} = file:read_file(filename:join([code:root_dir(), "releases", erlang:system_info(otp_release), "OTP_VERSION"])), io:put_chars(string:trim(binary_to_list(V))), halt().')
if [ "$actual_otp" != "$expected_otp" ]; then
  echo "Container OTP $actual_otp differs from .tool-versions ($expected_otp); update the base pin and toolchain together" >&2
  exit 1
fi

git init --quiet /opt/elixir
git -C /opt/elixir remote add origin https://github.com/elixir-lang/elixir.git
git -C /opt/elixir fetch --depth=1 origin "$revision"
git -C /opt/elixir checkout --quiet --detach FETCH_HEAD
[ "$(git -C /opt/elixir rev-parse HEAD)" = "$revision" ]
make -C /opt/elixir compile
[ "$(/opt/elixir/bin/elixir -e 'IO.write(System.version())')" = "$expected_elixir" ]
rm -rf /opt/elixir/.git
