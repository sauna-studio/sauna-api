import SaunaAPIDatabase
import SaunaAPIIdentity
public import SaunaAPIContract

extension ServiceAPI {
    public func staffGetProductSettings(_ input: Operations.StaffGetProductSettings.Input) async throws
        -> Operations.StaffGetProductSettings.Output {
        do {
            let (service, _) = try staffInventory()
            let settings = try await service.settings(facilityID: CancellationWire.identifier(input.path.facilityID),
                                                      productID: CancellationWire.identifier(input.path.productID))
            return .ok(.init(body: .json(settingsResponse(settings))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffChangeProductSettings(_ input: Operations.StaffChangeProductSettings.Input) async throws
        -> Operations.StaffChangeProductSettings.Output {
        do {
            let body: Components.Schemas.ProductSettingsRequest
            switch input.body { case .json(let value): body = value }
            let (service, context) = try staffInventory()
            guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
            let limits = body.conditions.map { ProductLimits(capacity: $0.capacity, minimumDurationMinutes: $0.minimumDurationMinutes,
                maximumDurationMinutes: $0.maximumDurationMinutes, minimumNights: $0.minimumNights, maximumNights: $0.maximumNights) }
            let sale = try body.expectedSale.map { ProductSettings.Sale(unitPriceMinor: try CancellationWire.minor($0.unitPriceMinor),
                priceRevision: $0.priceRevision, scheduleRevision: $0.scheduleRevision) }
            let request = try ProductSettingsRequest(revision: body.expectedRevision, name: body.name.map(ProductName.init),
                                                     limits: limits, published: body.published, sale: sale)
            let settings = try await service.changeSettings(facilityID: CancellationWire.identifier(input.path.facilityID),
                productID: CancellationWire.identifier(input.path.productID), request, csrfToken: csrf)
            return .ok(.init(body: .json(settingsResponse(settings))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffListSettingsChanges(_ input: Operations.StaffListSettingsChanges.Input) async throws
        -> Operations.StaffListSettingsChanges.Output {
        do {
            let (service, _) = try staffInventory()
            let page = try await service.settingsChanges(facilityID: CancellationWire.identifier(input.path.facilityID),
                productID: CancellationWire.identifier(input.path.productID), before: input.query.before, limit: input.query.limit ?? 100)
            let changes = try page.changes.map { change -> Components.Schemas.ProductSettingsChange in
                .init(revision: change.revision, recordedAt: try recordedInstant(change.recordedAt), previous: valuesResponse(change.previous),
                      current: valuesResponse(change.current), followsPrevious: change.followsPrevious)
            }
            return .ok(.init(body: .json(.init(changes: changes, next: page.next))))
        } catch { throw inventoryHTTPError(error) }
    }

    private func settingsResponse(_ settings: ProductSettings) -> Components.Schemas.ProductSettings {
        .init(kind: kindResponse(settings.kind), revision: settings.revision, matchesHistory: settings.revision == 0 ? nil : settings.isRecorded,
              name: settings.name, published: settings.published, conditions: settings.limits.map(limitsResponse), currency: settings.currency,
              sale: .init(unitPriceMinor: String(settings.sale.unitPriceMinor), priceRevision: settings.sale.priceRevision,
                          scheduleRevision: settings.sale.scheduleRevision))
    }

    private func valuesResponse(_ values: ProductSettingsChange.Values) -> Components.Schemas.ProductSettingsValues {
        .init(name: values.name, published: values.published, conditions: values.limits.map(limitsResponse))
    }

    private func limitsResponse(_ limits: ProductLimits) -> Components.Schemas.ProductLimits {
        .init(capacity: limits.capacity, minimumDurationMinutes: limits.minimumDurationMinutes, maximumDurationMinutes: limits.maximumDurationMinutes,
              minimumNights: limits.minimumNights, maximumNights: limits.maximumNights)
    }
}
