# Local Sellfile Sandbox

This directory is for account-scoped local test files.

- `account-sellfiles/*.hsf` holds local copies of active RSL Helper sellfiles.
- `exports/` holds files written by the account watcher.
- Both locations are ignored by Git because they can contain personal account rules.

The account watcher reads these files for display and validation only. It does not
modify the original sellfiles configured in RSL Helper.
