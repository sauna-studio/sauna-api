"""A preview offers terms. Acceptance and its lookup expose only the original receipt."""

import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract


class CancellationContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        paths = cls.document['paths']
        base = '/facilities/{facilityID}/reservation-cancellations'
        cls.routes = {suffix: paths[base + suffix] for suffix in ('/preview', '', '/receipt')}
        cls.booking = {'reservationID': '00000000-0000-4000-8000-000000000001'}
        cls.key = '00000000-0000-4000-b000-000000000002'
        cls.amount = {'currency': 'JPY', 'feeMinor': '0', 'refundMinor': str(2**63 - 1)}

    def validator(self, schema):
        return Draft202012Validator({'components': self.document['components'], **schema},
                                    format_checker=FormatChecker())

    def test_only_a_customer_with_csrf_can_use_these_posts(self):
        names = {'/preview': 'previewReservationCancellation', '': 'requestReservationCancellation',
                 '/receipt': 'getReservationCancellationReceipt'}
        for suffix, path in self.routes.items():
            self.assertEqual(set(path), {'post'})
            operation = path['post']
            self.assertEqual(operation['operationId'], names[suffix])
            self.assertEqual(operation['security'], [{'CustomerSession': []}])
            params = operation['parameters']
            fields = {'facilityID': 'path', 'Origin': 'header', 'X-Sauna-CSRF': 'header'}
            if suffix == '':
                fields['Idempotency-Key'] = 'header'
            self.assertEqual({p['name']: p['in'] for p in params}, fields)
            self.assertTrue(all(p['required'] for p in params))
            types = {p['name']: p['schema'] for p in params}
            self.assertEqual(types['Origin']['enum'], ['http://localhost:5173'])
            self.assertEqual(types['X-Sauna-CSRF'], {'type': 'string', 'minLength': 43, 'maxLength': 43})
            self.assertEqual(types['facilityID'], {'type': 'string', 'format': 'uuid'})
            self.assertTrue(operation['requestBody']['required'])

    def test_each_operation_has_one_source_for_its_key_and_costs(self):
        for suffix, extra in [('/preview', {}), ('', self.amount), ('/receipt', {'requestID': self.key})]:
            schema = self.routes[suffix]['post']['requestBody']['content']['application/json']['schema']
            validator = self.validator(schema)
            valid = {**self.booking, **extra}
            validator.validate(valid)
            for name in valid:
                self.assertFalse(validator.is_valid({k: v for k, v in valid.items() if k != name}))
                self.assertFalse(validator.is_valid({**valid, name: None}))
            for name in {'reason', 'facilityID', 'userID', 'requestID', 'currency', 'feeMinor', 'refundMinor',
                         'customerRule', 'acceptedAt', 'paymentID'} - valid.keys():
                self.assertFalse(validator.is_valid({**valid, name: 'injected'}))
            if suffix == '':
                for value in [0, '-1', '+1', '00', '1e3', '1.2', '１２', '1\n', '1' * 20]:
                    self.assertFalse(validator.is_valid({**valid, 'refundMinor': value}))
                self.assertFalse(validator.is_valid({**valid, 'currency': 'jpy'}))

    def test_application_uuid_has_the_same_version_and_variant_in_both_operations(self):
        header = next(p for p in self.routes['']['post']['parameters'] if p['name'] == 'Idempotency-Key')
        request = self.document['components']['schemas']['CancellationReceiptRequest']['properties']
        self.assertEqual(header['schema'], request['requestID'])
        validator = self.validator(header['schema'])
        validator.validate(self.key)
        validator.validate(self.key.upper())
        for invalid in [self.key.replace('4000', '1000'), self.key.replace('b000', 'f000'), self.key + '\n']:
            self.assertFalse(validator.is_valid(invalid))

    def test_no_receipt_implies_a_completed_refund_or_releases_private_identifiers(self):
        receipt = {**self.amount, 'acceptedAt': '2027-04-03T01:00:00.000001Z'}
        preview = {**self.amount, 'firstUseAt': '2027-04-04T01:00:00Z', 'customerRule': 'at_least_24_hours_before'}
        for suffix, route in self.routes.items():
            responses = route['post']['responses']
            expected = {'200', '400', '401', '403', '404', '413', '429', '503'}
            if suffix != '/receipt':
                expected.add('409')
                error = self.validator(responses['409']['content']['application/problem+json']['schema'])
                problem = {'type': 'about:blank', 'status': 409, 'title': 'Conflict'}
                error.validate(problem)
                self.assertFalse(error.is_valid({**problem, 'detail': 'private'}))
            self.assertEqual(set(responses), expected)
            ok = responses['200']
            cache = ok['headers']['Cache-Control']
            self.assertTrue(cache['required'])
            self.assertEqual(cache['schema']['pattern'], '^no-store$')
            result = self.validator(ok['content']['application/json']['schema'])
            valid = preview if suffix == '/preview' else receipt
            result.validate(valid)
            self.assertFalse(result.is_valid(receipt if suffix == '/preview' else preview))
            for extra in ['requestID', 'userID', 'credentialID', 'paymentID', 'reservationID', 'refunded', 'releasedAt']:
                self.assertFalse(result.is_valid({**valid, extra: 'private'}))
            if suffix == '/preview':
                result.validate({**preview, 'customerRule': 'before_start'})
                self.assertFalse(result.is_valid({**preview, 'customerRule': 'manual_review'}))
                self.assertFalse(result.is_valid({**preview, 'firstUseAt': '2027-04-04T01:00:01Z'}))
            else:
                self.assertFalse(result.is_valid({**receipt, 'acceptedAt': '2027-04-03T01:00:00Z'}))
