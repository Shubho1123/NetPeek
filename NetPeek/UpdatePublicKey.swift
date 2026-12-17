/// Ed25519 public key that release zips must be signed with
/// (`swift Scripts/update-sign.swift sign <zip>`). The private half lives
/// only at ~/.config/netpeek/update_ed25519.key on the release machine.
/// Changing this key means older builds will refuse every newer update.
enum UpdatePublicKey {
    static let base64 = "8fHu5MyCoodNqFvZgN+oRlFleQ741rBep9Fl4LEU1kM="
}
