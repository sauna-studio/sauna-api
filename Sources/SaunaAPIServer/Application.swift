public import Hummingbird
import OpenAPIHummingbird
import OpenAPIRuntime
import SaunaAPIContract
import SaunaAPIDatabase
import SaunaAPIIdentity
public import ServiceLifecycle

public func makeApplication(
  configuration: ServerConfiguration,
  api: ServiceAPI = .init(),
  services: [any Service] = [],
  traceHTTP: Bool = false
) throws -> some ApplicationProtocol {
  try makeApplication(configuration: configuration, api: api, services: services,
                      traceHTTP: traceHTTP, checkoutWebhook: nil)
}

func makeApplication(
  configuration: ServerConfiguration,
  api: ServiceAPI = .init(),
  services: [any Service] = [],
  traceHTTP: Bool = false,
  checkoutWebhook: StripeCheckoutWebhook?
) throws -> some ApplicationProtocol {
  let router = Router()
  var middlewares: [any ServerMiddleware] = []
  if traceHTTP { middlewares.append(LocalHTTPTracingMiddleware()) }
  let shared = api.authenticationClient.map { PasskeyRequestLimiter(client: $0) }
  middlewares += [
    StripeWebhookMiddleware(receiver: checkoutWebhook),
    AuthTransportMiddleware(passkeyLimiter: shared),
    PublicErrorMiddleware(),
  ]
  try api.registerHandlers(on: router, middlewares: middlewares)
  return Application(
    router: router,
    configuration: .init(
      address: .hostname(configuration.bindHost, port: configuration.port),
      serverName: nil
    ),
    services: services
  )
}
