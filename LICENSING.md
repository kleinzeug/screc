# How screc is licensed

The source is under the [MIT License](LICENSE) — clone it, build it,
change it, ship your fork.

Binaries distributed through the Mac App Store are covered by Apple's standard
End User License Agreement instead, and are sold for a small fee. Buying one is
never required — it exists for people who would rather not clone a repository
and build from source.

## Software by others

screc contains libraries under the MIT, BSD-3-Clause, Apache-2.0 and MPL-2.0
licences. [THIRD-PARTY.md](THIRD-PARTY.md) lists every one of them with its
version, licence and purpose, including the MCP Swift SDK and what it brings along; the app shows the full texts under
Settings › About › Acknowledgements.

- **For your fork:** all of them allow use in open and closed software, as long as
  their notices stay with it. libdatachannel and libjuice (MPL-2.0) ask for one thing
  more: if you change *their* files and pass the result on, publish those files
  under the same licence. screc uses them unmodified, and their source is in this
  repository.
- **For the App Store build:** Apple's agreement covers screc as a whole; it takes
  away none of the rights these licences give you to the libraries themselves.

## Contributing

If you improve screc, sending the change back upstream as a pull request is
appreciated. That is a request, not a condition of the license above.
