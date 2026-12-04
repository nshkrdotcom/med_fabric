#!/usr/bin/env bash
# Qualification input only; ordinary package configuration stays unchanged.
set -euo pipefail
umask 077
tool=$(cd "$(dirname "$0")" && pwd -P)
[[ $# == 2 ]] || { echo 'Use prepare_srtp_input.sh PROJECT NEW_INPUT_REPORT' >&2; exit 2; }
project=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
[[ ! -e $output && ! -L $output ]]
cd "$project"
# These providers are pure Elixir. Seed and verify the real scoped cache before
# compiling ex_libsrtp, which otherwise downloads an unchecked prebuilt payload.
mix deps.compile --include-children bundlex membrane_precompiled_dependency_provider
# Load only build dependencies. Preview's runtime configuration belongs to its
# service and is unnecessary for resolving the Bundlex cache location.
elixir -e '
  [script | args] = System.argv()
  System.argv(args)
  Mix.start()

  Mix.Project.in_project(:srtp_input, File.cwd!(), fn _ ->
    Mix.Task.run("deps.loadpaths", ["--no-deps-check", "--no-compile"])
    Code.require_file(script)
  end)
' -- "$tool/seed_srtp.exs" seed "$output"
