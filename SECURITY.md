# Security policy

## Supported versions

Only the latest release and `main` receive fixes.

## Reporting a vulnerability

Please report privately through
[GitHub private vulnerability reporting](https://github.com/Symbo-gif/qwen4-tools-web/security/advisories/new).
Do not open a public issue or discussion.

Include what you did, what happened, what you expected, and your llama.cpp build and model. This is a
spare-time project: expect a first answer within about a week.

## In scope

- `web_fetch` reaching this PC, the home network or other private addresses
- Another website or machine reaching the local server or its tools
- Secrets reaching the tools despite the environment scrubbing described in the README
- The chat page making the browser load content from the internet

## Known limits (documented, not vulnerabilities by themselves)

- **The tools run as you and are not confined to the workspace folder.**
- Any program on the PC can call `http://127.0.0.1:9932/tools` while the mode runs, without a prompt.
- Secret variables are recognised by name and shape, so an unusual one can slip through, and a command can read saved variables from the registry.
- Text read from the web or from files can contain instructions aimed at the model.
