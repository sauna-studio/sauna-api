"""Only the reservation identifier is accepted to start hosted checkout."""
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
