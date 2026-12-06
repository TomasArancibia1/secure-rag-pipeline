# Contributing to secure-rag-pipeline

Thanks for helping. Issues and pull requests in English or Spanish are welcome.

## Before you open a pull request

1. Export workflows from n8n with credentials **not** included, and keep the JSON formatted with 2-space indentation so diffs stay readable.
2. Run `python3 -c "import json,sys; [json.load(open(f)) for f in sys.argv[1:]]" workflows/*.json` (the CI does the same) and make sure nothing you commit contains real keys, personal emails, phone numbers or machine paths.
3. One concern per pull request. Say what you tested and what you could not test.

## Good first contributions

- Clearer docs and examples with fictional data (`example.com`).
- Test cases and sample sheets or SQL for the failure modes described in the README.
- Hardening ideas, especially anything that closes a limit the README lists as known.
