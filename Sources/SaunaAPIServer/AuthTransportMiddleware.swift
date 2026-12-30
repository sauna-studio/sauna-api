import Foundation
import HTTPTypes
import OpenAPIRuntime
import SaunaAPIContract
import SaunaAPIIdentity
import Synchronization

func isUTF8JSONContentType(_ field: String) -> Bool {
  guard field.utf8.allSatisfy({ (32...126).contains($0) || $0 == 9 }) else { return false }
  let parts = field.lowercased().split(separator: ";", omittingEmptySubsequences: false)
    .map { $0.trimmingCharacters(in: .whitespaces) }
  return parts == ["application/json"] || parts == ["application/json", "charset=utf-8"]
}

struct AuthHTTPFailure: Error, HTTPResponseConvertible {
  let status: HTTPResponse.Status
  var httpStatus: HTTPResponse.Status { status }
  var httpBody: HTTPBody? {
    let title: String
    switch status.code {
    case 400: title = "Bad Request"
    case 401: title = "Unauthorized"
    case 403: title = "Forbidden"
    case 404: title = "Not Found"
    case 409: title = "Conflict"
    case 413: title = "Payload Too Large"
    case 429: title = "Too Many Requests"
    default: title = "Service Unavailable"
    }
    return HTTPBody("{\"type\":\"about:blank\",\"title\":\"\(title)\",\"status\":\(status.code)}")
  }
  var httpHeaderFields: HTTPFields {
    [
      .contentType: "application/problem+json", .cacheControl: "no-store",
      HTTPField.Name("X-Content-Type-Options")!: "nosniff",
      HTTPField.Name("Content-Security-Policy")!: "frame-ancestors 'none'",
    ]
  }
  func response() -> (HTTPResponse, HTTPBody?) {
    (.init(status: status, headerFields: httpHeaderFields), httpBody)
  }
}

final class AuthResponseCookie: Sendable {
  let value = Mutex<String?>(nil)
}

struct AuthRequestContext: Sendable, CustomStringConvertible {
  @TaskLocal static var current: AuthRequestContext?
  let relyingParty: LocalPasskeyRelyingParty
  let cookies: [String: String]
  let csrfToken: String?
  let responseCookie = AuthResponseCookie()
  var description: String { "AuthRequestContext(<redacted>)" }
  var profile: String {
    switch relyingParty {
    case .customer: "customer"
    case .staff: "staff"
    }
  }
  var flowName: String { "__Host-sauna-\(profile)-flow" }
  var sessionName: String { "__Host-sauna-\(profile)-session" }
  func binding() throws -> PasskeyFlowBinding {
    guard let raw = cookies[flowName] else { throw AuthenticationError.rejected }
    do { return try .init(encoded: raw) } catch { throw AuthenticationError.rejected }
  }
  func token() throws -> AuthSessionToken {
    guard let raw = cookies[sessionName] else { throw AuthenticationError.rejected }
    do { return try .init(encoded: raw) } catch { throw AuthenticationError.rejected }
  }
  func setCookie(name: String, value: String, maxAge: Int) {
    responseCookie.value.withLock {
      $0 = "\(name)=\(value); Path=/; Max-Age=\(maxAge); Secure; HttpOnly; SameSite=Strict"
    }
  }
}

actor AuthRequestLimiter {
  private var buckets: [String: (ContinuousClock.Instant, Int)] = [:]
  private let limit: Int
  init(limit: Int = 240) { self.limit = limit }
  func allow(_ origin: String) -> Bool {
    let now = ContinuousClock.now
    let old = buckets[origin]
    if let old, old.0.duration(to: now) < .seconds(60) {
      guard old.1 < limit else { return false }
      buckets[origin] = (old.0, old.1 + 1)
    } else {
      buckets[origin] = (now, 1)
    }
    return true
  }
}

/// Cookie handling is explicit because the pinned generator does not support
/// cookie parameters (Issue #51). No cookie/token values enter exception descriptions/logs.
struct AuthTransportMiddleware: ServerMiddleware {
  let limiter: AuthRequestLimiter
  let passkeyLimiter: PasskeyRequestLimiter?
  init(limiter: AuthRequestLimiter = .init(), passkeyLimiter: PasskeyRequestLimiter? = nil) {
    self.limiter = limiter
    self.passkeyLimiter = passkeyLimiter
  }

  private static let passkeyAttempts = [
    Operations.BeginPasskeyRegistration.id, Operations.FinishPasskeyRegistration.id,
    Operations.BeginPasskeyAuthentication.id, Operations.FinishPasskeyAuthentication.id,
  ]

  func intercept(
    _ request: HTTPRequest, body: HTTPBody?, metadata: ServerRequestMetadata, operationID: String,
    next:
      @concurrent @Sendable (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (
        HTTPResponse, HTTPBody?
      )
  ) async throws -> (HTTPResponse, HTTPBody?) {
    guard operationID != "getHealth", operationID != "getVersion" else {
      return try await next(request, body, metadata)
    }
    if operationID == "getPublishedProducts" || operationID == "getPublishedProduct" || operationID == "getProductAvailability" {
      return try await publicCatalog(request, body: body, metadata: metadata, operationID: operationID, next: next)
    }
    do {
      let cancellation: AuthenticationTransportBody? = switch operationID {
      case Operations.PreviewReservationCancellation.id, Operations.StaffPreviewCancellation.id: .cancellationPreview
      case Operations.RequestReservationCancellation.id: .cancellationRequest
      case Operations.GetReservationCancellationReceipt.id, Operations.StaffGetCancellationReceipt.id: .cancellationReceipt
      case Operations.StaffCancelBooking.id: .facilityCancellation
      default: nil
      }
      let registersWithKey = operationID == Operations.StaffRegisterInventoryBlock.id || operationID == Operations.StaffRegisterShift.id
        || operationID == Operations.StaffSendBookingMessage.id
      let changesBlock = registersWithKey || operationID == Operations.StaffReleaseInventoryBlock.id
      let sendsMessage = operationID == Operations.SendBookingMessage.id
      let readsMessages = operationID == Operations.ListBookingMessages.id
      let readsPage = operationID == Operations.StaffListInventoryBlocks.id
        || operationID == Operations.StaffListAffectedBookings.id
        || operationID == Operations.StaffListFacilities.id || operationID == Operations.StaffListResources.id
        || operationID == Operations.StaffGetProductPrice.id || operationID == Operations.StaffListPriceChanges.id
        || operationID == Operations.StaffGetProductSchedule.id || operationID == Operations.StaffListScheduleChanges.id
        || operationID == Operations.StaffGetProductSettings.id || operationID == Operations.StaffListSettingsChanges.id
        || operationID == Operations.StaffListShifts.id || operationID == Operations.StaffListShiftChanges.id
        || operationID == Operations.StaffListMembers.id || readsMessages
        || operationID == Operations.StaffListConversations.id || operationID == Operations.StaffListBookingMessages.id
        || operationID == Operations.StaffListCancellations.id
      let changesRevision = operationID == Operations.StaffChangeProductPrice.id || operationID == Operations.StaffChangeProductSchedule.id
        || operationID == Operations.StaffChangeProductSettings.id || operationID == Operations.StaffChangeShift.id
        || operationID == Operations.StaffCancelShift.id || operationID == Operations.StaffSetMemberName.id
        || operationID == Operations.StaffDismissBookingMessages.id || operationID == Operations.StaffResolveRefund.id
        || operationID == Operations.StaffReleaseSeats.id
      let createsHold = operationID == "createInventoryHold"
      let changesHold = createsHold || operationID == "createReservation"
        || operationID == "cancelInventoryHold" || operationID == "createCheckoutSession"
      let readsReservation = operationID == "listCustomerReservations" || operationID == "getCustomerReservation"
      let staffCancellation = cancellation != nil && operationID.hasPrefix("staff")
      let requiresCartCSRF = changesHold || (cancellation != nil && !staffCancellation) || operationID == "createCartQuote" || sendsMessage
      let customerCart = requiresCartCSRF || readsReservation || readsMessages || operationID == "getCartQuote"
      if customerCart || staffCancellation || changesBlock || changesRevision || readsPage || operationID == "staffListOfferings" || operationID == "staffGetOffering" {
        try validateCatalogQuery(request, operationID: operationID)
      }
      let origins = request.headerFields.filter { $0.name == .origin }
      guard origins.count == 1 else { throw AuthHTTPFailure(status: .forbidden) }
      let origin = origins[0].value
      guard let party = LocalPasskeyRelyingParty(matchingOrigin: origin) else {
        throw AuthHTTPFailure(status: .forbidden)
      }
      if customerCart && party != .customer {
        throw AuthHTTPFailure(status: .forbidden)
      }
      if operationID.hasPrefix("staff"), party != .staff {
        throw AuthHTTPFailure(status: .forbidden)
      }
      guard await limiter.allow(origin) else { throw AuthHTTPFailure(status: .tooManyRequests) }
      if let passkeyLimiter, Self.passkeyAttempts.contains(operationID) {
        let allowed: Bool
        do {
          allowed = try await passkeyLimiter.admit(party)
        } catch {
          return AuthHTTPFailure(status: .serviceUnavailable).response()
        }
        guard allowed else { throw AuthHTTPFailure(status: .tooManyRequests) }
      }
      if let site = request.headerFields[HTTPField.Name("Sec-Fetch-Site")!], site != "same-origin",
        site != "none"
      {
        throw AuthHTTPFailure(status: .forbidden)
      }
      let csrfName = HTTPField.Name("X-Sauna-CSRF")!
      guard request.headerFields.filter({ $0.name == csrfName }).count <= 1 else {
        throw AuthHTTPFailure(status: .badRequest)
      }
      if requiresCartCSRF || staffCancellation || changesBlock || changesRevision, request.headerFields[csrfName] == nil {
        throw AuthHTTPFailure(status: .unauthorized)
      }
      if createsHold || sendsMessage || cancellation != nil || changesBlock || changesRevision || readsPage {
        let keyName = HTTPField.Name("Idempotency-Key")!
        let keys = request.headerFields.filter { $0.name == keyName }
        if createsHold || sendsMessage || registersWithKey || cancellation == .cancellationRequest || cancellation == .facilityCancellation {
          guard keys.count == 1, keys[0].value.utf8.count == 36, UUID(uuidString: keys[0].value) != nil else {
            throw AuthHTTPFailure(status: .badRequest)
          }
        } else if !keys.isEmpty {
          throw AuthHTTPFailure(status: .badRequest)
        }
      }
      if cancellation != nil {
        let types = request.headerFields.filter { $0.name == .contentType }
        guard body != nil, types.count == 1, isUTF8JSONContentType(types[0].value),
          request.headerFields[.contentEncoding] == nil
        else { throw AuthHTTPFailure(status: .badRequest) }
      }
      var cookies: [String: String] = [:]
      for header in request.headerFields.filter({ $0.name == .cookie }) {
        for piece in header.value.split(separator: ";") {
          let bits = piece.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
          guard bits.count == 2 else { throw AuthHTTPFailure(status: .badRequest) }
          let name = bits[0].trimmingCharacters(in: .whitespaces)
          guard name.hasPrefix("__Host-sauna-") else { continue }
          guard cookies[name] == nil else { throw AuthHTTPFailure(status: .badRequest) }
          cookies[name] = String(bits[1])
        }
      }
      var replay: HTTPBody?
      if let body {
        let bytes: Data
        do {
          bytes = try await authenticationDeadline {
            var collected = Data()
            for try await chunk in body {
              guard chunk.count <= 131_072 - collected.count else {
                throw AuthHTTPFailure(status: .contentTooLarge)
              }
              collected.append(contentsOf: chunk)
            }
            return collected
          }
        } catch is CancellationError { throw CancellationError() } catch let failure
          as AuthHTTPFailure
        { throw failure } catch { throw AuthHTTPFailure(status: .serviceUnavailable) }
        if let cancellation {
          do {
            try validateAuthenticationTransportJSON(bytes, shape: cancellation)
          } catch { throw AuthHTTPFailure(status: .badRequest) }
        } else if !bytes.isEmpty {
          guard !readsReservation, !readsPage, !changesBlock || registersWithKey,
            operationID != "getCartQuote", operationID != "cancelInventoryHold" else {
            throw AuthHTTPFailure(status: .badRequest)
          }
          guard
            request.headerFields[.contentType]?.split(separator: ";").first?.lowercased()
              == "application/json"
          else { throw AuthHTTPFailure(status: .badRequest) }
          do {
            let shape: AuthenticationTransportBody = switch operationID {
            case "createCartQuote": .cartQuote
            case "createInventoryHold": .inventoryHold
            case "createReservation": .reservation
            case "createCheckoutSession": .checkout
            case Operations.StaffRegisterInventoryBlock.id: .inventoryBlock
            case Operations.StaffRegisterShift.id: .shiftRegistration
            case Operations.StaffChangeShift.id: .shiftChange
            case Operations.StaffCancelShift.id: .shiftCancellation
            case Operations.StaffSetMemberName.id: .memberName
            case Operations.SendBookingMessage.id: .bookingMessage
            case Operations.StaffSendBookingMessage.id: .bookingReply
            case Operations.StaffDismissBookingMessages.id: .bookingDismissal
            case Operations.StaffResolveRefund.id: .refundResolution
            case Operations.StaffReleaseSeats.id: .seatRelease
            case Operations.StaffChangeProductPrice.id: .productPrice
            case Operations.StaffChangeProductSchedule.id: .productSchedule
            case Operations.StaffChangeProductSettings.id: .productSettings
            case "beginPasskeyRevocation": .revocationOptions
            default: operationID.hasPrefix("finish") ? .finish : .empty
            }
            try validateAuthenticationTransportJSON(bytes, shape: shape)
          } catch { throw AuthHTTPFailure(status: .badRequest) }
        }
        replay = HTTPBody(bytes)
      }
      let context = AuthRequestContext(
        relyingParty: party, cookies: cookies, csrfToken: request.headerFields[csrfName])
      let replayBody = replay
      let result = try await AuthRequestContext.$current.withValue(context) {
        try await next(request, replayBody, metadata)
      }
      try Task.checkCancellation()
      var response = result.0
      if response.status.code >= 400 {
        let allowed = [400, 401, 403, 404, 413, 429, 503]
        let conflicts = changesHold || sendsMessage || registersWithKey || changesRevision || cancellation == .cancellationRequest
          || (cancellation == .cancellationPreview && !staffCancellation) || cancellation == .facilityCancellation
        let status =
          allowed.contains(response.status.code) || (conflicts && response.status == .conflict)
          ? response.status
          : (response.status.code >= 500 ? HTTPResponse.Status.serviceUnavailable : .badRequest)
        return AuthHTTPFailure(status: status).response()
      }
      if let cookie = context.responseCookie.value.withLock({ $0 }) {
        response.headerFields[.setCookie] = cookie
      }
      response.headerFields[.cacheControl] = "no-store"
      response.headerFields[HTTPField.Name("X-Content-Type-Options")!] = "nosniff"
      response.headerFields[HTTPField.Name("Content-Security-Policy")!] = "frame-ancestors 'none'"
      return (response, result.1)
    } catch is CancellationError { throw CancellationError() } catch let failure as AuthHTTPFailure
    { return failure.response() } catch {
      if Task.isCancelled { throw CancellationError() }
      return AuthHTTPFailure(status: .serviceUnavailable).response()
    }
  }
  private func publicCatalog(
    _ request: HTTPRequest, body: HTTPBody?, metadata: ServerRequestMetadata, operationID: String,
    next: @concurrent @Sendable (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
  ) async throws -> (HTTPResponse, HTTPBody?) {
    do {
      try validateCatalogQuery(request, operationID: operationID)
      if let body {
        try await authenticationDeadline {
          for try await chunk in body {
            guard chunk.isEmpty else { throw AuthHTTPFailure(status: .badRequest) }
          }
        }
      }
      guard await limiter.allow("public-catalog") else { throw AuthHTTPFailure(status: .tooManyRequests) }
      let result = try await next(request, nil, metadata)
      try Task.checkCancellation()
      var response = result.0
      if response.status.code >= 400 {
        let status = [400,404,413,429,503].contains(response.status.code)
          ? response.status : (response.status.code >= 500 ? .serviceUnavailable : .badRequest)
        return AuthHTTPFailure(status: status).response()
      }
      response.headerFields[.setCookie] = nil
      response.headerFields[.cacheControl] = "no-store"
      response.headerFields[HTTPField.Name("X-Content-Type-Options")!] = "nosniff"
      response.headerFields[HTTPField.Name("Content-Security-Policy")!] = "frame-ancestors 'none'"
      return (response, result.1)
    } catch is CancellationError { throw CancellationError() }
    catch let error as AuthHTTPFailure { return error.response() }
    catch {
      if Task.isCancelled { throw CancellationError() }
      return AuthHTTPFailure(status: .serviceUnavailable).response()
    }
  }

}

func authHTTPError(_ error: any Error) -> any Error {
  if error is CancellationError || Task.isCancelled { return CancellationError() }
  if let error = error as? AuthenticationError {
    switch error {
    case .invalidInput: return AuthHTTPFailure(status: .badRequest)
    case .rejected: return AuthHTTPFailure(status: .unauthorized)
    case .unavailable: return AuthHTTPFailure(status: .serviceUnavailable)
    }
  }
  return AuthHTTPFailure(status: .serviceUnavailable)
}

private func validateCatalogQuery(_ request: HTTPRequest, operationID: String) throws {
    let allowed: Set<String>
    switch operationID {
    case "listCustomerReservations": allowed = ["scope", "limit", "before"]
    case "getCustomerReservation": allowed = ["scope"]
    case "getPublishedProducts": allowed = ["kind", "limit"]
    case "getProductAvailability": allowed = ["startsAt", "endsAt", "people"]
    case "staffListOfferings": allowed = ["kind", "limit", "publication"]
    case Operations.StaffListInventoryBlocks.id: allowed = ["startsAt", "endsAt", "limit", "after"]
    case Operations.StaffListShifts.id: allowed = ["startsAt", "endsAt", "limit", "after", "afterStartsAt"]
    case Operations.StaffListAffectedBookings.id, Operations.StaffListFacilities.id,
         Operations.StaffListResources.id, Operations.StaffListMembers.id: allowed = ["limit", "after"]
    case Operations.StaffListPriceChanges.id, Operations.StaffListScheduleChanges.id,
         Operations.StaffListSettingsChanges.id, Operations.StaffListShiftChanges.id: allowed = ["limit", "before"]
    case Operations.StaffGetProductSchedule.id: allowed = ["from", "through"]
    case Operations.ListBookingMessages.id, Operations.StaffListBookingMessages.id: allowed = ["limit", "before", "after"]
    case Operations.StaffListConversations.id: allowed = ["waiting", "limit", "after", "afterMessageAt"]
    case Operations.StaffListCancellations.id: allowed = ["attention", "limit", "after", "afterAcceptedAt"]
    default: allowed = []
    }
    let path = request.path ?? "/"
    guard path.utf8.count <= 4096, let components = URLComponents(string: path) else {
        throw AuthHTTPFailure(status: .badRequest)
    }
    var names = Set<String>()
    for item in components.queryItems ?? [] {
        guard allowed.contains(item.name), names.insert(item.name).inserted,
              let value = item.value, !value.isEmpty else { throw AuthHTTPFailure(status: .badRequest) }
    }
    if allowed.contains("scope"),
       !["before_checkout", "history"].contains(components.queryItems?.first(where: { $0.name == "scope" })?.value) {
        throw AuthHTTPFailure(status: .badRequest)
    }
    if operationID == "getProductAvailability" || operationID == Operations.StaffListInventoryBlocks.id
        || operationID == Operations.StaffListShifts.id, !names.isSuperset(of: ["startsAt", "endsAt"]) {
        throw AuthHTTPFailure(status: .badRequest)
    }
    // Half a position could repeat or skip entries.
    if operationID == Operations.StaffListShifts.id, names.contains("after") != names.contains("afterStartsAt") {
        throw AuthHTTPFailure(status: .badRequest)
    }
    if operationID == Operations.StaffListConversations.id, names.contains("after") != names.contains("afterMessageAt") {
        throw AuthHTTPFailure(status: .badRequest)
    }
    if operationID == Operations.StaffListCancellations.id, names.contains("after") != names.contains("afterAcceptedAt") {
        throw AuthHTTPFailure(status: .badRequest)
    }
    // The two directions have opposite orders.
    if allowed == ["limit", "before", "after"], names.isSuperset(of: ["before", "after"]) { throw AuthHTTPFailure(status: .badRequest) }
    if operationID == Operations.StaffGetProductSchedule.id, names != allowed { throw AuthHTTPFailure(status: .badRequest) }
}
