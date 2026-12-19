public enum LocalPasskeyRelyingParty: Sendable {
  case customer, staff

  public var id: String { "localhost" }
  public var origin: String {
    switch self {
    case .customer: "http://localhost:5173"
    case .staff: "http://localhost:5174"
    }
  }

  package init?(matchingOrigin origin: String) {
    if origin.utf8.elementsEqual(Self.customer.origin.utf8) { self = .customer }
    else if origin.utf8.elementsEqual(Self.staff.origin.utf8) { self = .staff }
    else { return nil }
  }

  var scope: PasskeyRelyingParty { .init(id: id, origin: origin) }
}

struct PasskeyRelyingParty: Sendable {
  let id: String
  let origin: String

  fileprivate init(id: String, origin: String) {
    self.id = id
    self.origin = origin
  }

  // Syntax alone cannot establish registrability or control of a domain. These
  // candidates cannot configure HTTP, account registration or session issuance.
  static func httpsCandidates(id: String, customer: String, staff: String) throws
    -> (customer: Self, staff: Self)
  {
    func matches(_ origin: String) -> Bool {
      let scheme = "https://".utf8
      guard origin.utf8.count <= scheme.count + 253, origin.utf8.starts(with: scheme) else { return false }
      let host = String(decoding: origin.utf8.dropFirst(scheme.count), as: UTF8.self)
      return validHost(host) && (host == id || host.hasSuffix("." + id))
    }
    guard validHost(id), matches(customer), matches(staff), customer != staff else {
      throw PasskeyVerificationError.invalidInput
    }
    return (.init(id: id, origin: customer), .init(id: id, origin: staff))
  }

  private static func validHost(_ host: String) -> Bool {
    guard host.utf8.count <= 253 else { return false }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.count >= 2, let suffix = labels.last, suffix != "localhost",
      suffix.utf8.allSatisfy({ (97...122).contains($0) }) else { return false }
    return labels.allSatisfy { label in
      (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
        && !label.hasPrefix("xn--") && label.utf8.allSatisfy {
          (97...122).contains($0) || (48...57).contains($0) || $0 == 45
        }
    }
  }
}
