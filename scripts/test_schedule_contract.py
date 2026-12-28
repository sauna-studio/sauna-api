"""A schedule change names its revision, and a closed day is never the result of an omission."""

import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract


class ScheduleContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        base = '/staff/facilities/{facilityID}/products/{productID}/schedule'
        cls.schedule = cls.document['paths'][base]
        cls.changes = cls.document['paths'][base + '-changes']

    def test_only_the_change_needs_csrf_and_can_conflict(self):
        self.assertEqual(set(self.schedule), {'get'})
        for operation, change in [(self.schedule['get'], False), (self.changes['get'], False), (self.changes['post'], True)]:
            self.assertEqual(operation['security'], [{'StaffSession': []}])
            headers = {p['name'] for p in operation['parameters'] if p['in'] == 'header'}
            self.assertEqual(headers, {'Origin', 'X-Sauna-CSRF'} if change else {'Origin'})
            self.assertEqual('409' in operation['responses'], change)

    def test_the_request_names_a_revision_and_the_state_of_each_day(self):
        validator = Draft202012Validator({'components': self.document['components'],
                                          '$ref': '#/components/schemas/ProductScheduleRequest'}, format_checker=FormatChecker())
        closed, opened = {'day': '2031-01-01', 'status': 'closed'}, {'day': '2031-01-01', 'status': 'open', 'opensMinute': 0, 'closesMinute': 1440}
        for valid in ({'expectedRevision': 0, 'rule': {}}, {'expectedRevision': 3, 'days': [closed, opened]},
                      {'expectedRevision': 0, 'rule': {'slotMinutes': 60}, 'days': [opened]}):
            validator.validate(valid)
        for bad in ({}, {'expectedRevision': 0}, {'rule': {}, 'days': [closed]}, {'expectedRevision': 0, 'days': []},
                    {'expectedRevision': 0, 'days': [closed] * 367}, {'expectedRevision': 0, 'days': [{'day': '2031-01-01'}]},
                    {'expectedRevision': 0, 'days': [{**closed, 'day': '2101-01-01'}]}, {'expectedRevision': 0, 'days': [{**opened, 'closesMinute': 1441}]},
                    {'expectedRevision': 0, 'rule': {'kind': 'day_tent'}}, {'expectedRevision': 0, 'rule': {'slotMinutes': 0}}):
            self.assertFalse(validator.is_valid(bad), bad)

    def test_replies_contain_no_people(self):
        for name in ('ProductSchedule', 'ProductScheduleResult', 'ProductScheduleChange', 'ProductScheduleChangePage', 'ProductDayChange', 'ProductRuleChange'):
            schema = self.document['components']['schemas'][name]
            self.assertIs(schema['additionalProperties'], False)
            for field in schema['properties']:
                self.assertNotRegex(field.lower(), 'user|name|actor')


if __name__ == '__main__':
    unittest.main()
