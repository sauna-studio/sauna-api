"""Customer cart quotes accept only selections and return exact server-calculated amounts."""
import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract


class CartContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        root = '/facilities/{facilityID}/cart-quotes'
        cls.create = cls.document['paths'][root]['post']
        cls.read = cls.document['paths'][root + '/{quoteID}']['get']

    def validator(self, schema):
        return Draft202012Validator({'components': self.document['components'], **schema},
                                    format_checker=FormatChecker())

    def test_customer_session_and_origin_are_required_and_only_creation_accepts_a_body(self):
        for operation in (self.create, self.read):
            self.assertEqual(operation['security'], [{'CustomerSession': []}])
            self.assertTrue(all(p['required'] for p in operation['parameters']))
            parameters = {p['name']: p for p in operation['parameters']}
            self.assertEqual(parameters['Origin']['schema']['enum'], ['http://localhost:5173'])
            self.assertEqual(parameters['Origin']['in'], 'header')
            self.assertEqual(parameters['facilityID']['in'], 'path')
            self.assertEqual(set(operation['responses']), {'200', '400', '401', '403', '404', '413', '429', '503'})
        self.assertTrue(self.create['requestBody']['required'])
        self.assertEqual({p['name']: p['in'] for p in self.create['parameters']},
                         {'facilityID': 'path', 'Origin': 'header', 'X-Sauna-CSRF': 'header'})
        self.assertNotIn('requestBody', self.read)
        self.assertEqual({p['name']: p['in'] for p in self.read['parameters']},
                         {'facilityID': 'path', 'quoteID': 'path', 'Origin': 'header'})

    def test_only_party_size_and_bounded_product_selections_are_accepted(self):
        validator = self.validator(self.create['requestBody']['content']['application/json']['schema'])
        item = {'productID': '00000000-0000-4000-8000-000000000001',
                'startsAt': '2032-02-29T09:00:00Z', 'endsAt': '2032-02-29T10:00:00Z', 'tents': 0}
        valid = {'people': 2, 'items': [item]}
        validator.validate(valid)
        validator.validate({**valid, 'items': [item] * 16})
        for changes in ({'people': 0}, {'people': 2**31}, {'items': []}, {'items': [item] * 17},
                        {'currency': 'JPY'}, {'totalMinor': '1'}, {'userID': item['productID']},
                        {'expiresAt': item['endsAt']}):
            self.assertFalse(validator.is_valid({**valid, **changes}), changes)
        for changes in ({'people': 2}, {'tents': -1}, {'tents': 2**31}, {'unitPriceMinor': '1'},
                        {'units': '1'}, {'totalMinor': '1'}, {'facilityID': item['productID']},
                        {'startsAt': '2032-02-29T09:00:01Z'}):
            self.assertFalse(validator.is_valid({**valid, 'items': [{**item, **changes}]}), changes)
        for key in item:
            self.assertFalse(validator.is_valid({**valid, 'items': [{k: v for k, v in item.items() if k != key}]}))

    def test_money_and_units_are_decimal_strings_and_inventory_is_never_promised(self):
        amount = '9007199254740993'
        item = {'productID': '00000000-0000-4000-8000-000000000001', 'kind': 'private_sauna',
                'startsAt': '2032-02-29T09:00:00Z', 'endsAt': '2032-02-29T10:00:00Z', 'tents': 0,
                'unitPriceMinor': amount, 'units': '1', 'totalMinor': amount}
        quote = {'facilityID': '00000000-0000-4000-8000-000000000002',
                 'quoteID': '00000000-0000-4000-8000-000000000003', 'people': 2,
                 'issuedAt': '2032-02-29T08:00:15Z', 'expiresAt': '2032-02-29T08:05:15Z',
                 'currency': 'JPY', 'totalMinor': amount, 'guaranteed': False, 'items': [item]}
        for operation in (self.create, self.read):
            validator = self.validator(operation['responses']['200']['content']['application/json']['schema'])
            validator.validate(quote)
            for changes in ({'guaranteed': True}, {'userID': quote['quoteID']}, {'currency': 'jpy'},
                            {'totalMinor': int(amount)}, {'totalMinor': '01'}, {'totalMinor': '-1'}, {'totalMinor': '1\n'},
                            {'items': [{**item, 'units': 1}]}, {'items': [{**item, 'units': '0'}]},
                            {'items': [{**item, 'unitPriceMinor': 0}]}, {'items': [{**item, 'totalMinor': 0}]}):
                self.assertFalse(validator.is_valid({**quote, **changes}), changes)
