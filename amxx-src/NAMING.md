# Plugin and field names

`openstrike_identity.sma` and `openstrike_ban.sma`, and the `openstrike_id`
userinfo field, carry the project name.

These three names form a **live contract**, so keep them in step:

- `openstrike_id` is the userinfo field the ban plugin reads to decide who
  a player is. Every ban is recorded against a value of that field, and the
  browser client writes the same key (`setinfo "openstrike_id"`). The client
  and the plugin must always use the identical string.

- The plugin filenames become the compiled `.amxx` names, which
  `plugins.ini` loads by name. Rename the source without updating the
  plugins list and the plugin silently does not load, which leaves players
  with no identity at all.

OpenStrike runs its own deployment with its own ban list. There is no
dual-key fallback and no migration shim: the `openstrike_id` field is the
only identity signal, read the same way by the client and both plugins.
