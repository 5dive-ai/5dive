# shellcheck shell=bash
# model-latest: frozen — scripts/model-latest.sh --apply never rewrites a file with this mark.
#
# freeze_pins <root> — set the bump pins in a COPY of models.sh and header.sh to
# the fixed ids the model-latest harnesses' fake catalogs list. Without it the
# harnesses graded whatever main pins that day, so a real bump broke them: the
# rewrite moved claude-opus-5-5 in the assertions but not
# anthropic/claude-opus-5.5 in the catalog (DIVE-11301). Each edit is on the
# pin's shipped line, so the locators are still graded against the real files.
freeze_pins() {
  perl -pi -e '
    s/^(codex_model_default\(\) .*)"gpt-[\d.]+-sol"/$1"gpt-6.2-sol"/;
    s/^(codex_model_light\(\) .*)"gpt-[\d.]+-luna"/$1"gpt-6-luna"/;
    s/^(\s*opus\)\s+printf .%s. )"claude-[\w-]+"/$1"claude-opus-5-5"/;
    s/^(\s*sonnet\)\s+printf .%s. )"claude-[\w-]+"/$1"claude-sonnet-5-5"/;
    s/^(\s*fable\)\s+printf .%s. )"claude-[\w-]+"/$1"claude-fable-5-2"/;
    s/^(\s*haiku\)\s+printf .%s. )"claude-[\w-]+"/$1"claude-haiku-5-5"/;
    s/^(\s*opus\)\s+printf .%s\\n. )claude-.* ;;/$1claude-opus-5 claude-opus-4-8 ;;/;
  ' "$1/src/lib/models.sh"
  perl -pi -e '
    s/^(  \[google\]=)"gemini-[\d.]+-flash"/$1"gemini-3.5-flash"/;
    s/^(  \[google\]=)"google\/gemini-[\d.]+-flash"/$1"google\/gemini-3.5-flash"/;
    s/^(  \[moonshot\]=)"moonshot\/kimi-k[\d.]+"/$1"moonshot\/kimi-k2.6"/;
    s/^(  \[moonshot\]=)"kimi-k[\d.]+-pro"/$1"kimi-k3.1-pro"/;
    s/^(  \[moonshot\]=)"kimi-k[\d.]+"/$1"kimi-k3"/;
  ' "$1/src/header.sh"
}
