import SaunaAPIDatabase
import SaunaAPIIdentity
public import SaunaAPIContract

extension ServiceAPI {
    public func staffGetProductSchedule(_ input: Operations.StaffGetProductSchedule.Input) async throws
        -> Operations.StaffGetProductSchedule.Output {
        do {
            let (service, _) = try staffInventory()
            let schedule = try await service.schedule(facilityID: CancellationWire.identifier(input.path.facilityID),
                productID: CancellationWire.identifier(input.path.productID), from: .init(input.query.from), through: .init(input.query.through))
            let days = schedule.days.sorted { $0.key < $1.key }.map { day, hours in
                Components.Schemas.ProductOpenDay(day: day.text, opensMinute: hours.opensMinute, closesMinute: hours.closesMinute)
            }
            return .ok(.init(body: .json(.init(kind: kindResponse(schedule.kind), revision: schedule.revision,
                today: schedule.today.text, rule: schedule.rule.map(ruleResponse), openDays: days))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffChangeProductSchedule(_ input: Operations.StaffChangeProductSchedule.Input) async throws
        -> Operations.StaffChangeProductSchedule.Output {
        do {
            let body: Components.Schemas.ProductScheduleRequest
            switch input.body { case .json(let value): body = value }
            let (service, context) = try staffInventory()
            guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
            var days: [ScheduleDay: OpeningHours?] = [:]
            for item in body.days ?? [] {
                let day = try ScheduleDay(item.day)
                guard days.index(forKey: day) == nil else { throw InventoryError.invalidInput }
                switch (item.status, item.opensMinute, item.closesMinute) {
                case (.open, let opens?, let closes?): days[day] = .some(try .init(opensMinute: opens, closesMinute: closes))
                case (.closed, nil, nil): days.updateValue(nil, forKey: day)
                default: throw InventoryError.invalidInput
                }
            }
            let rule = body.rule.map { SalesRule(slotMinutes: $0.slotMinutes, checkInMinute: $0.checkInMinute, checkOutMinute: $0.checkOutMinute) }
            let result = try await service.changeSchedule(facilityID: CancellationWire.identifier(input.path.facilityID),
                productID: CancellationWire.identifier(input.path.productID), revision: body.expectedRevision, rule: rule, days: days,
                csrfToken: csrf)
            return .ok(.init(body: .json(.init(revision: result.revision, remainingAllocations: result.remainingAllocations))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffListScheduleChanges(_ input: Operations.StaffListScheduleChanges.Input) async throws
        -> Operations.StaffListScheduleChanges.Output {
        do {
            let (service, _) = try staffInventory()
            let page = try await service.scheduleChanges(facilityID: CancellationWire.identifier(input.path.facilityID),
                productID: CancellationWire.identifier(input.path.productID), before: input.query.before, limit: input.query.limit ?? 10)
            let changes = try page.changes.map { change -> Components.Schemas.ProductScheduleChange in
                let days = change.days.map { day in
                    Components.Schemas.ProductDayChange(day: day.day.text, previous: day.previous.map(hoursResponse), current: day.current.map(hoursResponse))
                }
                let rule = change.rule.map { Components.Schemas.ProductRuleChange(previous: $0.previous.map(ruleResponse), current: ruleResponse($0.current)) }
                return .init(revision: change.revision, recordedAt: try recordedInstant(change.recordedAt), rule: rule, days: days)
            }
            return .ok(.init(body: .json(.init(changes: changes, next: page.next))))
        } catch { throw inventoryHTTPError(error) }
    }

    private func hoursResponse(_ hours: OpeningHours) -> Components.Schemas.OpeningHours {
        .init(opensMinute: hours.opensMinute, closesMinute: hours.closesMinute)
    }

    private func ruleResponse(_ rule: SalesRule) -> Components.Schemas.ProductSalesRule {
        .init(slotMinutes: rule.slotMinutes, checkInMinute: rule.checkInMinute, checkOutMinute: rule.checkOutMinute)
    }

    private func kindResponse(_ kind: ProductKind) -> Components.Schemas.ProductKind {
        switch kind {
        case .privateSauna: .privateSauna
        case .sharedSauna: .sharedSauna
        case .dayTent: .dayTent
        case .overnightTent: .overnightTent
        }
    }
}
