# Security policy

## Do not post keys in public

This project works with the band's **pairing key (AuthKey / `encryptKey`)**. Anyone holding this key can
control your band over Bluetooth when nearby.

- **DO NOT** open an issue, pull request or comment that includes the key, `encryptKey`, a real `peripheralID`/`did`,
  the Mi Fitness folder, or logs containing any of those values. The app's logs usually mask the key,
  but read them again yourself before pasting.
- If you posted one by accident: **unpair the band in Mi Fitness and pair it again** so the key changes, then delete what you posted
  (copies may remain in edit history or caches).
- When reporting a bug, replace sensitive values with `<REDACTED>`.

## Reporting a security issue

If you find a vulnerability (for example the app leaks the key, writes it to a log or file, or authentication is weak):

1. **Do not** open a public issue.
2. Use the repository's **Report a vulnerability** feature (Security → Advisories) on GitHub to report privately.
3. Describe the steps to reproduce, the version, and the impact. You do not need to (and should not) send a real key.

This is a personal project with no guaranteed response time, but reports will be read and handled as capacity allows.

## Scope

This project is not affiliated with Xiaomi. Issues in the band firmware, Mi Fitness or Xiaomi's protocol
should be reported to Xiaomi, not here.
