"""Staff entries are personal data. Replies say what a role may see, and requests name the revision they replace."""

import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract

ID = '00000000-0000-4000-8000-000000000001'


class ShiftContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        paths, base = cls.document['paths'], '/staff/facilities/{facilityID}'
        shift = base + '/shifts/{shiftID}'
        cls.reads = [paths[base + '/shifts']['get'], paths[shift + '/changes']['get'], paths[base + '/members']['get']]
        cls.register = paths[base + '/shifts']['post']
        cls.writes = [cls.register, paths[shift]['put'], paths[shift + '/cancel']['post'],
                      paths[base + '/members/{personID}/name']['put']]

    def validator(self, name):
        return Draft202012Validator({'components': self.document['components'], '$ref': f'#/components/schemas/{name}'},
                                    format_checker=FormatChecker())

    def test_only_writes_need_csrf_and_only_registration_needs_a_key(self):
        for operation in self.reads + self.writes:
            self.assertEqual(operation['security'], [{'StaffSession': []}])
            headers = {p['name'] for p in operation['parameters'] if p['in'] == 'header'}
            expected = {'Origin'} | ({'X-Sauna-CSRF'} if operation in self.writes else set())
            self.assertEqual(headers, expected | ({'Idempotency-Key'} if operation is self.register else set()))
            self.assertEqual('409' in operation['responses'], operation in self.writes)
            self.assertEqual('requestBody' in operation, operation in self.writes)

    def test_requests_name_everything_they_replace(self):
        period = {'startsAt': '2100-01-01T00:00:00Z', 'endsAt': '2100-01-01T08:00:00Z'}
        for name, valid in [('StaffShiftRegistration', {'personID': ID, 'kind': 'work', **period}),
                            ('StaffShiftChangeRequest', {'expectedRevision': 1, **period}),
                            ('StaffShiftCancellation', {'expectedRevision': 1}),
                            ('StaffMemberNameRequest', {'expectedRevision': 0, 'name': '佐藤'})]:
            validator = self.validator(name)
            validator.validate(valid)
            for field in valid:
                self.assertFalse(validator.is_valid({k: v for k, v in valid.items() if k != field}))
                self.assertFalse(validator.is_valid({**valid, field: None}))
            self.assertFalse(validator.is_valid({**valid, 'note': 'private'}))
        for revision in (0, 2**31 - 1):
            self.assertFalse(self.validator('StaffShiftCancellation').is_valid({'expectedRevision': revision}))
        self.assertFalse(self.validator('StaffShiftRegistration').is_valid(
            {'personID': ID, 'kind': 'leave', 'leaveCategory': 'illness', **period}))

    def test_a_reply_can_leave_out_what_staff_may_not_see(self):
        entry = {'id': ID, 'personID': ID, 'currentMember': True, 'kind': 'leave', 'startsAt': '2100-01-01T00:00:00Z',
                 'endsAt': '2100-01-02T00:00:00Z', 'cancelled': False}
        validator = self.validator('StaffShift')
        validator.validate(entry)
        validator.validate({**entry, 'name': '佐藤', 'leaveCategory': 'paid', 'revision': 3})
        for extra in ({'email': 'x@example.com'}, {'role': 'staff'}, {'otherFacility': ID}):
            self.assertFalse(validator.is_valid({**entry, **extra}))
        self.assertEqual(self.validator('StaffShiftPosition').schema['components']['schemas']['StaffShiftPosition']['required'],
                         ['after', 'afterStartsAt'])


if __name__ == '__main__':
    unittest.main()
