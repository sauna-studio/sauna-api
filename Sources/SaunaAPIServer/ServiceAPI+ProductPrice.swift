import Foundation
import SaunaAPIDatabase
import SaunaAPIIdentity
public import SaunaAPIContract

extension ServiceAPI {
    public func staffGetProductPrice(_ input: Operations.StaffGetProductPrice.Input) async throws
        -> Operations.StaffGetProductPrice.Output {
        do {
            let (service, _) = try staffInventory()
            let price = try await service.price(facilityID: CancellationWire.identifier(input.path.facilityID),
                                                productID: CancellationWire.identifier(input.path.productID))
            return .ok(.init(body: .json(priceResponse(price))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffChangeProductPrice(_ input: Operations.StaffChangeProductPrice.Input) async throws
        -> Operations.StaffChangeProductPrice.Output {
        do {
            let body: Components.Schemas.ProductPriceRequest
            switch input.body { case .json(let value): body = value }
            let (service, context) = try staffInventory()
            guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
            let price = try await service.changePrice(facilityID: CancellationWire.identifier(input.path.facilityID),
                productID: CancellationWire.identifier(input.path.productID), to: CancellationWire.minor(body.unitPriceMinor),
                expected: CancellationWire.minor(body.expectedUnitPriceMinor), revision: body.expectedRevision, csrfToken: csrf)
            return .ok(.init(body: .json(priceResponse(price))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffListPriceChanges(_ input: Operations.StaffListPriceChanges.Input) async throws
        -> Operations.StaffListPriceChanges.Output {
        do {
            let (service, _) = try staffInventory()
            let page = try await service.priceChanges(facilityID: CancellationWire.identifier(input.path.facilityID),
                productID: CancellationWire.identifier(input.path.productID), before: input.query.before, limit: input.query.limit ?? 100)
            let changes = try page.changes.map { change -> Components.Schemas.ProductPriceChange in
                .init(revision: change.revision, currency: change.currency, previousMinor: String(change.previousMinor),
                      priceMinor: String(change.priceMinor), recordedAt: try recordedInstant(change.recordedAt),
                      followsPrevious: change.followsPrevious)
            }
            return .ok(.init(body: .json(.init(changes: changes, next: page.next))))
        } catch { throw inventoryHTTPError(error) }
    }

    private func priceResponse(_ price: ProductPrice) -> Components.Schemas.ProductPrice {
        .init(currency: price.currency, unitPriceMinor: String(price.unitPriceMinor), revision: price.revision,
              matchesHistory: price.revision == 0 ? nil : price.isRecorded)
    }
}
