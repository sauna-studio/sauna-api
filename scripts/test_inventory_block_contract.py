"""Staff stops name their scope, and the replies leave out who acted."""

import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract


class InventoryBlockContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        base = '/staff/facilities/{facilityID}/inventory-blocks'
        paths = cls.document['paths']
        cls.operations = {
            'staffListInventoryBlocks': paths[base]['get'], 'staffRegisterInventoryBlock': paths[base]['post'],
            'staffReleaseInventoryBlock': paths[base + '/{blockID}/release']['post'],
            'staffListAffectedBookings': paths[base + '/{blockID}/affected-bookings']['get'],
        }

    def test_only_staff_can_call_and_only_changes_need_csrf(self):
        for name, operation in self.operations.items():
            with self.subTest(name=name):
                self.assertEqual(operation['operationId'], name)
                self.assertEqual(operation['security'], [{'StaffSession': []}])
                headers = {p['name']: p for p in operation['parameters'] if p['in'] == 'header'}
                self.assertEqual(headers['Origin']['schema']['enum'], ['http://localhost:5174'])
                expected = {'Origin'}
                if not name.startswith('staffList'):
                    expected.add('X-Sauna-CSRF')
                if name == 'staffRegisterInventoryBlock':
                    expected.add('Idempotency-Key')
                self.assertEqual(set(headers), expected)
                self.assertTrue(all(p['required'] for p in headers.values()))
                self.assertEqual('409' in operation['responses'], name == 'staffRegisterInventoryBlock')
                self.assertEqual('requestBody' in operation, name == 'staffRegisterInventoryBlock')

    def test_a_request_must_name_its_scope(self):
        validator = Draft202012Validator({'components': self.document['components'],
                                          '$ref': '#/components/schemas/InventoryBlockRequest'}, format_checker=FormatChecker())
        valid = {'scope': 'facility', 'startsAt': '2100-01-01T00:00:00Z', 'endsAt': '2100-01-02T00:00:00Z', 'reason': 'flood'}
        validator.validate(valid)
        validator.validate({**valid, 'scope': 'resource', 'resourceID': '00000000-0000-4000-8000-000000000001'})
        for name in valid:
            self.assertFalse(validator.is_valid({k: v for k, v in valid.items() if k != name}))
        for extra in ({'resourceID': None}, {'note': 'text'}, {'userID': 'x'}, {'reason': 'party'}, {'endsAt': '2100-01-02T00:00:30Z'}):
            self.assertFalse(validator.is_valid({**valid, **extra}))

    def test_replies_contain_no_people(self):
        schemas = self.document['components']['schemas']
        for name in ('InventoryBlock', 'InventoryBlockRegistration', 'InventoryBlockRelease', 'InventoryBlockPage',
                     'AffectedBooking', 'AffectedHold', 'AffectedReservation', 'AffectedAllocation', 'AffectedBookingPage'):
            self.assertIs(schemas[name]['additionalProperties'], False)
            for field in schemas[name]['properties']:
                self.assertNotRegex(field.lower(), 'user|name|mail|phone|request')


if __name__ == '__main__':
    unittest.main()
