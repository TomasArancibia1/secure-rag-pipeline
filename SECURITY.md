# Security policy

## Reporting a vulnerability

Please do not open a public issue for a security problem. Use GitHub's private "Report a vulnerability" feature on this repository (Security tab, "Advisories"). Include what you did, what you expected, what happened, and the commit you tested. This is a young project maintained by one person: expect an acknowledgement within a few days and a fix or a clear written answer after that.

## What is in scope

The workflow JSON files and templates in this repository: unsafe defaults, data exposure, injection paths and anything that could make a deployment leak data or act without the owner's intent.

## What is not in scope

Your own n8n instance, credentials, Google or Supabase projects, and third-party services. Review every workflow before importing it and run it with the least privileges that work. The limits that are known and documented in the README are tracked there rather than treated as new reports.

## Secrets

No real keys, passwords, tokens or personal data belong in this repository. If you find one, report it privately as above.
