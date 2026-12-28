"""A settings change names its revision, and publishing names the price and schedule that were seen."""

import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract


class SettingsContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        base = '/staff/facilities/{facilityID}/products/{productID}/settings'
        cls.settings = cls.document['paths'][base]
        cls.changes = cls.document['paths'][base + '-changes']

    def test_only_the_change_needs_csrf_and_can_conflict(self):
        self.assertEqual(set(self.settings), {'get'})
        for operation, change in [(self.settings['get'], False), (self.changes['get'], False), (self.changes['post'], True)]:
            self.assertEqual(operation['security'], [{'StaffSession': []}])
            headers = {p['name'] for p in operation['parameters'] if p['in'] == 'header'}
            self.assertEqual(headers, {'Origin', 'X-Sauna-CSRF'} if change else {'Origin'})
            self.assertEqual('409' in operation['responses'], change)

    def test_no_other_operation_writes_products(self):
        product = '/staff/facilities/{facilityID}/products/{productID}'
        self.assertEqual(set(self.document['paths'][product]), {'get'})
        self.assertEqual(set(self.document['paths'][product + '/offering']), {'get'})

    def test_the_request_has_a_revision_and_complete_parts(self):
        validator = Draft202012Validator({'components': self.document['components'],
                                          '$ref': '#/components/schemas/ProductSettingsRequest'}, format_checker=FormatChecker())
        conditions = {'capacity': 6, 'minimumDurationMinutes': 60, 'maximumDurationMinutes': 120, 'minimumNights': 0, 'maximumNights': 0}
        sale = {'unitPriceMinor': '200', 'priceRevision': 0, 'scheduleRevision': 3}
        for valid in ({'name': 'A'}, {'conditions': conditions}, {'published': False}, {'published': True, 'expectedSale': sale, 'conditions': conditions}):
            validator.validate({'expectedRevision': 0, **valid})
            self.assertFalse(validator.is_valid(valid))
        for bad in ({}, {'name': ''}, {'name': 'a' * 201}, {'name': None}, {'kind': 'day_tent'}, {'conditions': {'capacity': 6}},
                    {'conditions': {**conditions, 'kind': 'day_tent'}}, {'published': 'true'}, {'published': True, 'expectedSale': {'priceRevision': 0}}):
            self.assertFalse(validator.is_valid({'expectedRevision': 0, **bad}), bad)

    def test_replies_contain_no_people(self):
        for name in ('ProductSettings', 'ProductSettingsValues', 'ProductSettingsChange', 'ProductSettingsChangePage', 'ProductSale', 'ProductLimits'):
            schema = self.document['components']['schemas'][name]
            self.assertIs(schema['additionalProperties'], False)
            for field in schema['properties']:
                self.assertNotRegex(field.lower(), 'user|actor')


if __name__ == '__main__':
    unittest.main()
