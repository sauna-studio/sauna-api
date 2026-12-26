"""A price change names the price it replaces and never says who made it."""

import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract


class PriceContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        base = '/staff/facilities/{facilityID}/products/{productID}/price'
        cls.price = cls.document['paths'][base]
        cls.changes = cls.document['paths'][base + '-changes']

    def test_only_the_change_needs_csrf_and_can_conflict(self):
        for operation, change in [(self.price['get'], False), (self.price['put'], True), (self.changes['get'], False)]:
            self.assertEqual(operation['security'], [{'StaffSession': []}])
            headers = {p['name'] for p in operation['parameters'] if p['in'] == 'header'}
            self.assertEqual(headers, {'Origin', 'X-Sauna-CSRF'} if change else {'Origin'})
            self.assertEqual('409' in operation['responses'], change)

    def test_the_request_always_names_the_price_and_revision_it_replaces(self):
        validator = Draft202012Validator({'components': self.document['components'],
                                          '$ref': '#/components/schemas/ProductPriceRequest'}, format_checker=FormatChecker())
        valid = {'unitPriceMinor': '300', 'expectedUnitPriceMinor': '200', 'expectedRevision': 0}
        validator.validate(valid)
        for price in ('0', '1', '999999999', '1000000000'):
            validator.validate({**valid, 'unitPriceMinor': price})
        for name in valid:
            self.assertFalse(validator.is_valid({k: v for k, v in valid.items() if k != name}))
        for bad in ({'unitPriceMinor': 300}, {'unitPriceMinor': '1000000001'}, {'unitPriceMinor': '2000000000'}, {'unitPriceMinor': '01'},
                    {'unitPriceMinor': '-1'}, {'expectedRevision': -1}, {'expectedRevision': '0'}, {'currency': 'JPY'}):
            self.assertFalse(validator.is_valid({**valid, **bad}))

    def test_replies_contain_no_people(self):
        for name in ('ProductPrice', 'ProductPriceChange', 'ProductPriceChangePage'):
            schema = self.document['components']['schemas'][name]
            self.assertIs(schema['additionalProperties'], False)
            for field in schema['properties']:
                self.assertNotRegex(field.lower(), 'user|name|actor')


if __name__ == '__main__':
    unittest.main()
