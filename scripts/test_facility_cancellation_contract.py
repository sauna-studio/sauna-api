"""The facility sees bookings, acceptances and refunds, never the customer or a payment identifier."""

import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract


class FacilityCancellationContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        base = '/staff/facilities/{facilityID}/reservation-cancellations'
        cls.routes = {suffix: cls.document['paths'][base + suffix] for suffix in ('/preview', '', '/receipt')}
        cls.booking = {'reservationID': '00000000-0000-4000-8000-000000000001'}
        cls.key = '00000000-0000-4000-b000-000000000002'
        cls.accepted = '2027-04-03T01:00:00.000001Z'

    def validator(self, schema):
        return Draft202012Validator({'components': self.document['components'], **schema},
                                    format_checker=FormatChecker())

    def body(self, suffix):
        return self.validator(self.routes[suffix]['post']['requestBody']['content']['application/json']['schema'])

    def answer(self, suffix):
        return self.validator(self.routes[suffix]['post']['responses']['200']['content']['application/json']['schema'])

    def test_only_staff_with_csrf_can_use_these_posts(self):
        names = {'/preview': 'staffPreviewCancellation', '': 'staffCancelBooking', '/receipt': 'staffGetCancellationReceipt'}
        for suffix, path in self.routes.items():
            self.assertEqual(set(path), {'get', 'post'} if suffix == '' else {'post'})
            operation = path['post']
            self.assertEqual(operation['operationId'], names[suffix])
            self.assertEqual(operation['security'], [{'StaffSession': []}])
            fields = {'facilityID': 'path', 'Origin': 'header', 'X-Sauna-CSRF': 'header'}
            if suffix == '':
                fields['Idempotency-Key'] = 'header'
            self.assertEqual({p['name']: p['in'] for p in operation['parameters']}, fields)
            self.assertTrue(all(p['required'] for p in operation['parameters']))
            origin = next(p for p in operation['parameters'] if p['name'] == 'Origin')
            self.assertEqual(origin['schema']['enum'], ['http://localhost:5174'])
            expected = {'200', '400', '401', '403', '404', '413', '429', '503'} | ({'409'} if suffix == '' else set())
            self.assertEqual(set(operation['responses']), expected)

    def test_a_decision_names_one_booking_a_known_reason_and_the_confirmed_amount(self):
        decision = {**self.booking, 'reason': 'flood', 'currency': 'JPY', 'refundMinor': '1000'}
        for suffix, valid in [('/preview', self.booking), ('', decision), ('/receipt', {**self.booking, 'requestID': self.key})]:
            validator = self.body(suffix)
            validator.validate(valid)
            for name in valid:
                self.assertFalse(validator.is_valid({k: v for k, v in valid.items() if k != name}))
                self.assertFalse(validator.is_valid({**valid, name: None}))
            self.assertFalse(validator.is_valid({**valid, 'feeMinor': '0'}))
            self.assertFalse(validator.is_valid({**valid, 'userID': self.key}))
        validator = self.body('')
        for change in [dict(reason='storm'), dict(currency='jpy'), dict(refundMinor=1000), dict(refundMinor='-1')]:
            self.assertFalse(validator.is_valid({**decision, **change}))

    def test_a_preview_never_describes_the_customer_or_the_payment(self):
        base = {'state': 'available', 'currency': 'JPY', 'totalMinor': '1000'}
        validator = self.answer('/preview')
        for state in ['unpaid', 'inactive', 'started', 'own_booking', 'needs_review']:
            validator.validate({**base, 'state': state, 'firstUseAt': self.accepted})
        validator.validate({**base, 'refundMinor': '1000', 'uncoveredAllocations': 0, 'firstUseAt': self.accepted})
        validator.validate({**base, 'state': 'accepted', 'refundMinor': '0', 'acceptedAt': self.accepted, 'acceptedBy': 'customer'})
        for name in base:
            self.assertFalse(validator.is_valid({k: v for k, v in base.items() if k != name}))
        for change in [dict(userID=self.key), dict(paymentID='pi_test'), dict(decidedBy=self.key), dict(reason='flood'),
                       dict(state='refunded'), dict(uncoveredAllocations=-1), dict(acceptedBy=self.key)]:
            self.assertFalse(validator.is_valid({**base, **change}), change)

    def test_an_acceptance_is_not_reported_as_a_refund(self):
        receipt = {'currency': 'JPY', 'refundMinor': '1000', 'reason': 'flood', 'acceptedAt': self.accepted}
        for suffix in ['', '/receipt']:
            validator = self.answer(suffix)
            validator.validate(receipt)
            for name in receipt:
                self.assertFalse(validator.is_valid({k: v for k, v in receipt.items() if k != name}))
            for change in [dict(refundedAt=self.accepted), dict(status='refunded'), dict(decidedBy=self.key)]:
                self.assertFalse(validator.is_valid({**receipt, **change}))
            self.assertIn('does not establish', self.routes[suffix]['post']['responses']['200']['description'])


    def test_staff_read_refunds_without_csrf_and_continue_from_a_whole_position(self):
        operation = self.routes['']['get']
        self.assertEqual(operation['operationId'], 'staffListCancellations')
        self.assertEqual(operation['security'], [{'StaffSession': []}])
        parameters = {p['name']: p for p in operation['parameters']}
        self.assertEqual(set(parameters), {'facilityID', 'Origin', 'attention', 'limit', 'after', 'afterAcceptedAt'})
        self.assertEqual({name for name, p in parameters.items() if p['required']}, {'facilityID', 'Origin'})
        self.assertEqual(set(operation['responses']), {'200', '400', '401', '403', '404', '413', '429', '503'})
        position = {'after': self.key, 'afterAcceptedAt': self.accepted}
        validator = self.validator({'$ref': '#/components/schemas/StaffCancellationPosition'})
        validator.validate(position)
        for name in position:
            self.assertFalse(validator.is_valid({k: v for k, v in position.items() if k != name}))

    def test_a_listed_refund_names_its_problem_but_no_person_or_payment(self):
        entry = {**self.booking, 'acceptedAt': self.accepted, 'acceptedBy': 'facility', 'firstUseAt': self.accepted,
                 'paidAt': self.accepted, 'problems': [], 'revision': 0, 'seats': 'held', 'currency': 'JPY', 'totalMinor': '1000', 'refundMinor': '1000', 'refundStatus': 'pending'}
        resolution = {'outcome': 'not_needed', 'covered': True, 'recordedAt': self.accepted, 'recordedBy': self.key}
        validator = self.validator({'$ref': '#/components/schemas/StaffCancellation'})
        validator.validate(entry)
        validator.validate({**entry, 'refundStatus': 'succeeded', 'refundedAt': self.accepted, 'attention': 'dispute',
                            'problems': ['dispute'], 'revision': 1, 'resolution': resolution})
        for name in entry:
            self.assertFalse(validator.is_valid({k: v for k, v in entry.items() if k != name}))
        for change in [dict(userID=self.key), dict(decidedBy=self.key), dict(refundID='re_test'), dict(paymentID='pi_test'),
                       dict(requestID=self.key), dict(refundStatus='stopped'), dict(attention='other_refund'), dict(attention=None),
                       dict(problems=['unknown']), dict(problems=['failed', 'failed']), dict(resolution={**resolution, 'outcome': 'reopened'}),
                       dict(resolution={**resolution, 'note': 'free text'})]:
            self.assertFalse(validator.is_valid({**entry, **change}), change)


    def test_a_resolution_names_what_the_person_saw_and_has_no_free_text(self):
        operation = self.document['paths']['/staff/facilities/{facilityID}/reservation-cancellations/resolution']['post']
        self.assertEqual(operation['security'], [{'StaffSession': []}])
        self.assertEqual({p['name'] for p in operation['parameters']}, {'facilityID', 'Origin', 'X-Sauna-CSRF'})
        self.assertIn('409', operation['responses'])
        request = {**self.booking, 'expectedRevision': 0, 'problems': ['failed'], 'outcome': 'refunded_in_stripe'}
        validator = self.validator({'$ref': '#/components/schemas/StaffRefundResolutionRequest'})
        validator.validate(request)
        for name in request:
            self.assertFalse(validator.is_valid({k: v for k, v in request.items() if k != name}))
        validator.validate({**request, 'problems': []})
        for change in [dict(problems=['unknown']), dict(outcome='done'), dict(note='text'), dict(recordedBy=self.key),
                       dict(expectedRevision=-1), dict(expectedRevision=1000)]:
            self.assertFalse(validator.is_valid({**request, **change}), change)


    def test_giving_up_seats_names_the_resolution_and_claims_no_release(self):
        operation = self.document['paths']['/staff/facilities/{facilityID}/reservation-cancellations/seat-release']['post']
        self.assertEqual(operation['security'], [{'StaffSession': []}])
        self.assertEqual({p['name'] for p in operation['parameters']}, {'facilityID', 'Origin', 'X-Sauna-CSRF'})
        self.assertIn('409', operation['responses'])
        self.assertIn('not free yet', operation['responses']['200']['description'])
        request = {**self.booking, 'expectedRevision': 1}
        validator = self.validator({'$ref': '#/components/schemas/StaffSeatReleaseRequest'})
        validator.validate(request)
        for name in request:
            self.assertFalse(validator.is_valid({k: v for k, v in request.items() if k != name}))
        validator.validate({**request, 'expectedRevision': 0})
        for change in [dict(expectedRevision=-1), dict(expectedRevision=1001), dict(note='text')]:
            self.assertFalse(validator.is_valid({**request, **change}), change)


if __name__ == '__main__':
    unittest.main()
