# Trademarks

"TTYrant" and the TTYrant logo and app icon are trademarks of Will Fitch.

TTYrant's code is licensed under the GNU General Public License, version 3 (see
[LICENSE](LICENSE)). That license covers the code, not the name or the icon. As
an additional term under section 7(e) of the GPL, it grants no rights to use
them as trademarks.

## You may

- Say that your project is based on TTYrant, forked from TTYrant, or works with
  TTYrant, or describe TTYrant itself, in accurate, plain text.
- Redistribute unmodified official releases under their own name.
- Use the name in articles, reviews, talks and tutorials.

## You may not

- Distribute a modified version as "TTYrant", or under a name confusingly similar
  to it.
- Use the TTYrant logo or app icon, or a confusingly similar one, for a modified
  version, a fork or another product.
- Suggest that your project, product or service is official, or is endorsed by
  or connected with TTYrant, when it is not.

## Forks

If you distribute a modified version, change the following before you release it:

- the app's name (`PRODUCT_NAME` in the Xcode project, the window and menu titles)
- the bundle identifier (`com.ttyrant.TTYrant`)
- the app icon (`App/Assets.xcassets` and `App/AppIconFramed.icns`, drawn by `Tools/draw-icon.swift`)
- the update feed (`Updater.feedURL` in `Sources/TTYrantUI/Updater.swift` and
  `SUPublicEDKey` in `Support/Info.plist`),
  so your users don't receive TTYrant's updates and TTYrant's users don't
  receive yours

Commands and file locations named after the project (`ttyrant`,
`~/.config/ttyrant`) may stay as they are, for compatibility.

## Other projects' marks

PostgreSQL and MySQL, and their logos, belong to their respective owners.
TTYrant uses them only to identify the database a connection uses, and is not
affiliated with or endorsed by them.

Questions about a use not covered here: open an issue on
[the repository](https://github.com/ratchet-relay/ttyrant/issues).
