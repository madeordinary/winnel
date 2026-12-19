## Summary

- What changed and why?

## Verification checklist

- [ ] `bash scripts/test-offline.sh` passes (synthetic named pasteboards & temp vaults only)
- [ ] `bash scripts/update-localizations.sh --check` passes
- [ ] `bash scripts/package.sh && bash scripts/verify-package.sh` passes (if packaging/resources changed)
- [ ] No personal clipboard data, Keychain secrets, local paths (`/Users/`, `/var/folders/`), or private working files staged
- [ ] Preserves FIFO repository ownership across awaits and post-await authorization checks
- [ ] Documentation updated (`README.md`, `docs/`) if user-visible behavior changed
