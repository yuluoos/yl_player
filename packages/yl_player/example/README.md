# yl_player example

To try the published sample, add `yl_player` to a Flutter application and
copy [lib/main.dart](lib/main.dart) into the application's `lib/main.dart`.
The [full example project](https://github.com/yuluoos/yl_player/tree/main/packages/yl_player/example)
and its platform test hosts are available in the repository.

Enter a resolved
HTTP(S) media URL, choose live or on-demand intent, then Load and play. The page
creates one Player outside `build`, renders `YlPlayerView`, observes every
asynchronous command, ignores obsolete completions, preserves a session after a
rejected Stop, clears it after an accepted Stop, and disposes safely.

Check the [support matrix](https://github.com/yuluoos/yl_player/blob/main/docs/platform-support.md)
and [policy semantics](https://github.com/yuluoos/yl_player/blob/main/docs/policies.md)
for platform-specific routes.
