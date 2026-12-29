"""Messages are personal data. The two sides see different fields, and a reply names what its writer had read."""

import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract

ID = '00000000-0000-4000-8000-000000000001'
TIME = '2100-01-01T00:00:00.000001Z'


class MessageContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        paths = cls.document['paths']
        messages = '/facilities/{facilityID}/reservations/{reservationID}/messages'
        cls.customer = paths[messages]
        cls.staff = paths['/staff' + messages]
        cls.dismiss = paths['/staff' + messages + '/dismiss']['post']
        cls.list = paths['/staff/facilities/{facilityID}/conversations']['get']

    def validator(self, name):
        return Draft202012Validator({'components': self.document['components'], '$ref': f'#/components/schemas/{name}'},
                                    format_checker=FormatChecker())

    def test_each_side_has_its_session_and_only_new_messages_need_a_key(self):
        for operation, session in [(self.customer['get'], 'Customer'), (self.customer['post'], 'Customer'), (self.staff['get'], 'Staff'),
                                   (self.staff['post'], 'Staff'), (self.dismiss, 'Staff'), (self.list, 'Staff')]:
            self.assertEqual(operation['security'], [{f'{session}Session': []}])
            writes = 'requestBody' in operation
            sends = writes and operation is not self.dismiss
            headers = {p['name'] for p in operation['parameters'] if p['in'] == 'header'}
            self.assertEqual(headers, {'Origin'} | ({'X-Sauna-CSRF'} if writes else set()) | ({'Idempotency-Key'} if sends else set()))
            self.assertEqual('409' in operation['responses'], sends)
            self.assertIn('429', operation['responses'])

    def test_customers_never_receive_the_colleague_and_staff_never_the_customer(self):
        message = {'number': 1, 'from': 'facility', 'text': 'はい', 'sentAt': TIME}
        for name in ('BookingMessage', 'StaffBookingMessage'):
            validator = self.validator(name)
            validator.validate(message)
            for extra in ({'customerID': ID}, {'dismissedBy': ID}, {'readAt': TIME}):
                self.assertFalse(validator.is_valid({**message, **extra}))
        named = {**message, 'senderID': ID, 'senderName': '佐藤'}
        self.validator('StaffBookingMessage').validate(named)
        self.assertFalse(self.validator('BookingMessage').is_valid(named))
        self.assertFalse(self.validator('BookingMessagePage').is_valid({'messages': [], 'more': False, 'waiting': True}))
        conversation = {'reservationID': ID, 'status': 'confirmed', 'products': ['P'], 'startsAt': TIME, 'endsAt': TIME,
                        'lastNumber': 0, 'waiting': False}
        validator = self.validator('StaffConversation')
        validator.validate(conversation)
        for extra in ({'userID': ID}, {'totalMinor': '1'}, {'paymentStatus': 'paid'}):
            self.assertFalse(validator.is_valid({**conversation, **extra}))

    def test_replies_name_what_was_read_and_positions_are_complete(self):
        for name, valid in [('BookingMessageRequest', {'text': 'a'}), ('StaffBookingMessageRequest', {'seenNumber': 0, 'text': 'a'}),
                            ('StaffBookingDismissal', {'seenNumber': 1}),
                            ('StaffConversationPosition', {'after': ID, 'afterMessageAt': TIME})]:
            validator = self.validator(name)
            validator.validate(valid)
            for field in valid:
                self.assertFalse(validator.is_valid({k: v for k, v in valid.items() if k != field}))
                self.assertFalse(validator.is_valid({**valid, field: None}))
            self.assertFalse(validator.is_valid({**valid, 'html': 'a'}))
        self.assertFalse(self.validator('StaffBookingDismissal').is_valid({'seenNumber': 0}))


if __name__ == '__main__':
    unittest.main()
