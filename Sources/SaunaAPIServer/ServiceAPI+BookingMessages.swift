import Foundation
import HTTPTypes
import SaunaAPIDatabase
import SaunaAPIIdentity
public import SaunaAPIContract

extension ServiceAPI {
    private func bookingMessages(_ profile: LocalPasskeyRelyingParty) throws -> (service: BookingMessageService, context: AuthRequestContext) {
        guard let client = authenticationClient else { throw AuthenticationError.unavailable }
        guard let context = AuthRequestContext.current, context.relyingParty == profile else { throw AuthHTTPFailure(status: .forbidden) }
        return (.init(client: client, token: try context.token(), relyingParty: profile), context)
    }

    private func bookingWrite(_ profile: LocalPasskeyRelyingParty) throws -> (service: BookingMessageService, csrf: String) {
        let (service, context) = try bookingMessages(profile)
        guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
        return (service, csrf)
    }

    private func messageError(_ error: any Error) -> any Error {
        error is BookingMessageLimitReached ? AuthHTTPFailure(status: .tooManyRequests) : inventoryHTTPError(error)
    }

    private func messageRange(before: Int?, after: Int?) throws -> BookingMessageRange {
        switch (before, after) {
        case (nil, nil): .latest
        case (let number?, nil): .before(number)
        case (nil, let number?): .after(number)
        default: throw InventoryError.invalidInput
        }
    }

    public func listBookingMessages(_ input: Operations.ListBookingMessages.Input) async throws -> Operations.ListBookingMessages.Output {
        do {
            let page = try await bookingMessages(.customer).service.messages(facilityID: CancellationWire.identifier(input.path.facilityID),
                reservationID: CancellationWire.identifier(input.path.reservationID),
                range: messageRange(before: input.query.before, after: input.query.after), limit: input.query.limit ?? 50)
            let messages = try page.messages.map { message in
                Components.Schemas.BookingMessage(number: message.number, from: message.isFromCustomer ? .customer : .facility,
                                                  text: message.text, sentAt: try recordedInstant(message.sentAt))
            }
            return .ok(.init(body: .json(.init(messages: messages, more: page.hasMore))))
        } catch { throw messageError(error) }
    }

    public func sendBookingMessage(_ input: Operations.SendBookingMessage.Input) async throws -> Operations.SendBookingMessage.Output {
        do {
            let body: Components.Schemas.BookingMessageRequest
            switch input.body { case .json(let value): body = value }
            let (service, csrf) = try bookingWrite(.customer)
            let number = try await service.send(.init(body.text), facilityID: CancellationWire.identifier(input.path.facilityID),
                reservationID: CancellationWire.identifier(input.path.reservationID),
                requestID: CancellationWire.identifier(input.headers.idempotencyKey), csrfToken: csrf)
            return .ok(.init(body: .json(.init(number: number))))
        } catch { throw messageError(error) }
    }

    public func staffListConversations(_ input: Operations.StaffListConversations.Input) async throws -> Operations.StaffListConversations.Output {
        do {
            var after: StaffConversationCursor?
            if let id = input.query.after, let time = input.query.afterMessageAt {
                after = try .init(microseconds: CancellationWire.microseconds(time), id: CancellationWire.identifier(id))
            }
            let page = try await bookingMessages(.staff).service.conversations(facilityID: CancellationWire.identifier(input.path.facilityID),
                onlyWaiting: input.query.waiting ?? false, after: after, limit: input.query.limit ?? 50)
            let next = try page.next.map {
                Components.Schemas.StaffConversationPosition(after: $0.id.uuidString, afterMessageAt: try CancellationWire.acceptedAt($0.microseconds))
            }
            return .ok(.init(body: .json(.init(conversations: try page.conversations.map(conversationResponse), next: next))))
        } catch { throw messageError(error) }
    }

    public func staffListBookingMessages(_ input: Operations.StaffListBookingMessages.Input) async throws -> Operations.StaffListBookingMessages.Output {
        do {
            let page = try await bookingMessages(.staff).service.staffMessages(facilityID: CancellationWire.identifier(input.path.facilityID),
                reservationID: CancellationWire.identifier(input.path.reservationID),
                range: messageRange(before: input.query.before, after: input.query.after), limit: input.query.limit ?? 50)
            let messages = try page.messages.map { entry in
                Components.Schemas.StaffBookingMessage(number: entry.message.number, from: entry.message.isFromCustomer ? .customer : .facility,
                    text: entry.message.text, sentAt: try recordedInstant(entry.message.sentAt), senderID: entry.senderID?.uuidString,
                    senderName: entry.senderName)
            }
            return .ok(.init(body: .json(.init(conversation: try conversationResponse(page.conversation), messages: messages, more: page.hasMore))))
        } catch { throw messageError(error) }
    }

    public func staffSendBookingMessage(_ input: Operations.StaffSendBookingMessage.Input) async throws -> Operations.StaffSendBookingMessage.Output {
        do {
            let body: Components.Schemas.StaffBookingMessageRequest
            switch input.body { case .json(let value): body = value }
            let (service, csrf) = try bookingWrite(.staff)
            let number = try await service.reply(.init(body.text), facilityID: CancellationWire.identifier(input.path.facilityID),
                reservationID: CancellationWire.identifier(input.path.reservationID), seen: body.seenNumber,
                requestID: CancellationWire.identifier(input.headers.idempotencyKey), csrfToken: csrf)
            return .ok(.init(body: .json(.init(number: number))))
        } catch { throw messageError(error) }
    }

    public func staffDismissBookingMessages(_ input: Operations.StaffDismissBookingMessages.Input) async throws -> Operations.StaffDismissBookingMessages.Output {
        do {
            let body: Components.Schemas.StaffBookingDismissal
            switch input.body { case .json(let value): body = value }
            let (service, csrf) = try bookingWrite(.staff)
            let conversation = try await service.dismiss(facilityID: CancellationWire.identifier(input.path.facilityID),
                reservationID: CancellationWire.identifier(input.path.reservationID), seen: body.seenNumber, csrfToken: csrf)
            return .ok(.init(body: .json(try conversationResponse(conversation))))
        } catch { throw messageError(error) }
    }

    private func conversationResponse(_ conversation: StaffConversation) throws -> Components.Schemas.StaffConversation {
        guard let status = Components.Schemas.StaffConversation.StatusPayload(rawValue: conversation.status.rawValue) else {
            throw InventoryError.unavailable
        }
        return .init(reservationID: conversation.reservationID.uuidString, status: status, products: conversation.products,
                     startsAt: try recordedInstant(conversation.visit.startsAt), endsAt: try recordedInstant(conversation.visit.endsAt),
                     lastNumber: conversation.lastNumber,
                     lastMessageAt: try conversation.lastMessage.map { try CancellationWire.acceptedAt($0.microseconds) }, waiting: conversation.isWaiting)
    }
}
