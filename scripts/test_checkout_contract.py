"""Hosted checkout and signed event delivery use separate trust boundaries."""
import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract


class CheckoutContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        cls.create = cls.document['paths']['/facilities/{facilityID}/checkout-sessions']['post']

    def validator(self, schema):
        return Draft202012Validator({'components': self.document['components'], **schema},
                                    format_checker=FormatChecker())

    def test_customer_session_origin_and_csrf_are_required(self):
        self.assertEqual(self.create['operationId'], 'createCheckoutSession')
        self.assertEqual(self.create['security'], [{'CustomerSession': []}])
        fields = self.create['parameters']
        self.assertEqual({p['name']: p['in'] for p in fields},
                         {'facilityID': 'path', 'Origin': 'header', 'X-Sauna-CSRF': 'header'})
        self.assertTrue(all(p['required'] for p in fields))
        schemas = {p['name']: p['schema'] for p in fields}
        self.assertEqual(schemas['facilityID'], {'type': 'string', 'format': 'uuid'})
        self.assertEqual(schemas['Origin']['enum'], ['http://localhost:5173'])
        self.assertEqual(schemas['X-Sauna-CSRF'], {'type': 'string', 'minLength': 43, 'maxLength': 43})

    def test_client_cannot_set_price_payment_state_redirects_or_idempotency(self):
        request = self.create['requestBody']
        self.assertTrue(request['required'])
        validator = self.validator(request['content']['application/json']['schema'])
        valid = {'reservationID': '00000000-0000-4000-8000-000000000001'}
        validator.validate(valid)
        for invalid in ({}, {'reservationID': 'invalid'}, {'reservationID': None}, [valid], None):
            self.assertFalse(validator.is_valid(invalid))
        for extra in ['facilityID', 'holdID', 'userID', 'amount', 'totalMinor', 'currency', 'items',
                      'paymentStatus', 'expiresAt', 'idempotencyKey', 'successURL', 'cancelURL']:
            self.assertFalse(validator.is_valid({**valid, extra: '1'}), extra)

    def test_success_exposes_only_the_private_link_reservation_and_deadline(self):
        response = self.create['responses']['200']
        header = response['headers']['Cache-Control']
        self.assertTrue(header['required'])
        self.validator(header['schema']).validate('no-store')
        self.assertFalse(self.validator(header['schema']).is_valid('public'))
        validator = self.validator(response['content']['application/json']['schema'])
        valid = {'reservationID': '00000000-0000-4000-8000-000000000001',
                 'checkoutURL': 'https://checkout.stripe.com/c/pay/fixture',
                 'expiresAt': '2032-01-01T00:10:50Z'}
        validator.validate(valid)
        for key in valid:
            self.assertFalse(validator.is_valid({k: v for k, v in valid.items() if k != key}))
            self.assertFalse(validator.is_valid({**valid, key: 'invalid'}))
        for extra in ['userID', 'idempotencyKey', 'clientSecret', 'sessionID', 'confirmed']:
            self.assertFalse(validator.is_valid({**valid, extra: 'private'}), extra)
        for invalid in ['http://checkout.stripe.com/c/pay/fixture', 'https://checkout.stripe.com:8080/test',
                        'https://checkout.stripe.com.invalid/test', 'https://checkout.stripe.com@invalid.test/x',
                        'https://example@checkout.stripe.com/x', 'https://checkout.stripe.com/x\n']:
            self.assertFalse(validator.is_valid({**valid, 'checkoutURL': invalid}))

    def test_errors_return_only_fixed_problem_details(self):
        responses = self.create['responses']
        self.assertEqual(set(responses), {'200', '400', '401', '403', '404', '409', '413', '429', '503'})
        conflict = self.validator(responses['409']['content']['application/problem+json']['schema'])
        problem = {'type': 'about:blank', 'title': 'Conflict', 'status': 409}
        conflict.validate(problem)
        self.assertFalse(conflict.is_valid({**problem, 'detail': 'private'}))
        self.assertEqual(responses['503'], {'$ref': '#/components/responses/LocalFacilityUnavailable'})

    def test_checkout_webhook_uses_only_a_signature_and_acknowledges_without_a_body(self):
        hook = self.document['paths']['/webhooks/stripe/checkout']['post']
        self.assertEqual(hook['operationId'], 'receiveStripeCheckoutEvent')
        self.assertEqual(hook['security'], [{'StripeSignature': []}])
        signature = self.document['components']['securitySchemes']['StripeSignature']
        self.assertEqual((signature['type'], signature['in'], signature['name']),
                         ('apiKey', 'header', 'Stripe-Signature'))
        self.assertTrue(hook['requestBody']['required'])
        self.assertEqual(set(hook['requestBody']['content']), {'application/json'})
        responses = hook['responses']
        self.assertEqual(set(responses), {'204', '400', '413', '503'})
        self.assertNotIn('content', responses['204'])
        header = responses['204']['headers']['Cache-Control']
        self.assertTrue(header['required'])
        self.validator(header['schema']).validate('no-store')
        for status, title in [(400, 'Bad Request'), (413, 'Payload Too Large'), (503, 'Service Unavailable')]:
            schema = responses[str(status)]['content']['application/problem+json']['schema']
            problem = {'type': 'about:blank', 'title': title, 'status': status}
            self.validator(schema).validate(problem)
            self.assertFalse(self.validator(schema).is_valid({**problem, 'detail': 'private'}))

    def test_checkout_webhook_requires_test_mode_event_and_nested_session(self):
        hook = self.document['paths']['/webhooks/stripe/checkout']['post']
        validator = self.validator(hook['requestBody']['content']['application/json']['schema'])
        session = {'object': 'checkout.session', 'mode': 'payment', 'id': 'cs_test_one', 'livemode': False,
                   'status': 'complete', 'payment_status': 'paid', 'payment_intent': 'pi_one',
                   'amount_total': 3200, 'currency': 'jpy'}
        event = {'object': 'event', 'id': 'evt_one', 'type': 'checkout.session.completed', 'livemode': False,
                 'api_version': '2026-12-16.endive', 'data': {'object': session}}
        validator.validate(event)
        validator.validate({**event, 'data': {'object': {**session, 'payment_status': 'unpaid',
                                                         'payment_intent': None}}})
        for key in event:
            self.assertFalse(validator.is_valid({k: v for k, v in event.items() if k != key}))
        for change in [{'livemode': True}, {'type': 'charge.succeeded'}, {'api_version': 'other'}, {'data': {}},
                       {'id': 'evt_one\n'}]:
            self.assertFalse(validator.is_valid({**event, **change}))
        for change in [{'livemode': True}, {'mode': 'setup'}, {'id': 'cs_live_one'}, {'currency': 'JPY'},
                       {'id': 'cs_test_one\n'}, {'currency': 'jpy\n'}, {'payment_intent': 'pi_one\n'},
                       {'amount_total': 2**63}, {'amount_total': 0}, {'amount_total': '3200'}, {'payment_intent': 'other'}]:
            self.assertFalse(validator.is_valid({**event, 'data': {'object': {**session, **change}}}))
