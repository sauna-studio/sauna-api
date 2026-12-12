"""The public catalog contract cannot select private visibility or expose identities."""
import unittest

from jsonschema import Draft202012Validator

from validate_openapi import load_contract, resolve, response_schema


class CatalogContractTests(unittest.TestCase):
    def test_anonymous_contract_has_only_public_selectors_and_bounded_projection(self):
        document = load_contract()
        base = '/facilities/{facilityID}/products'
        listing = document['paths'][base]['get']
        detail = document['paths'][base + '/{productID}']['get']
        self.assertEqual(listing['security'], [])
        self.assertEqual(detail['security'], [])
        self.assertEqual({p['name'] for p in listing['parameters']}, {'facilityID', 'kind', 'limit'})
        self.assertEqual({p['name'] for p in detail['parameters']}, {'facilityID', 'productID'})
        schema = document['components']['schemas']['ProductOffering']
        self.assertFalse(schema['additionalProperties'])
        self.assertEqual(set(schema['properties']), {
            'facilityID', 'id', 'name', 'kind', 'capacity', 'minimumDurationMinutes',
            'maximumDurationMinutes', 'minimumNights', 'maximumNights', 'published'})
        self.assertEqual(document['components']['schemas']['ProductOfferings']['properties']['products']['maxItems'], 100)

    def test_availability_requires_a_bounded_public_search_and_never_promises_inventory(self):
        document = load_contract()
        path = '/facilities/{facilityID}/products/{productID}/availability'
        operation = document['paths'][path]['get']
        self.assertEqual(operation['operationId'], 'getProductAvailability')
        self.assertEqual(operation['security'], [])
        self.assertNotIn('requestBody', operation)
        parameters = {p['name']: p for p in operation['parameters']}
        self.assertEqual({k: p['in'] for k, p in parameters.items()}, {
            'facilityID': 'path', 'productID': 'path', 'startsAt': 'query', 'endsAt': 'query', 'people': 'query'})
        self.assertEqual({k for k, p in parameters.items() if p['required']},
                         {'facilityID', 'productID', 'startsAt', 'endsAt'})
        self.assertEqual(parameters['people']['schema'], {
            'type': 'integer', 'minimum': 1, 'maximum': 2147483647, 'default': 1})
        for field in ('startsAt', 'endsAt'):
            minute = Draft202012Validator(resolve(document, parameters[field]['schema']))
            minute.validate('2032-02-29T23:59:00Z')
            for invalid in ('2032-02-29T23:59:01Z', '2032-02-29T24:00:00Z',
                            '2032-02-29T23:59:00+09:00', '2032-02-29T23:59:00Z\n'):
                self.assertFalse(minute.is_valid(invalid))
        schema = response_schema(document, path, '200', 'application/json')
        fields = {name: resolve(document, value) for name, value in schema['properties'].items()}
        self.assertEqual(set(fields), {'remaining', 'unit', 'status', 'guaranteed'})
        self.assertEqual(set(schema['required']), set(fields))
        self.assertEqual(set(fields['unit']['enum']), {'seats', 'resources'})
        self.assertEqual(set(fields['status']['enum']), {'available', 'sold_out', 'closed', 'party_too_large'})
        result = Draft202012Validator({**schema, 'properties': fields})
        valid = {'remaining': 2, 'unit': 'seats', 'status': 'available', 'guaranteed': False}
        result.validate(valid)
        for invalid in [{'guaranteed': True}, {'resourceID': 'private'}, {'remaining': -1},
                        {'remaining': 2**53}, {'remaining': 1.5}]:
            self.assertFalse(result.is_valid({**valid, **invalid}))

    def test_staff_publication_edit_requires_session_origin_csrf_and_all_conditions(self):
        document = load_contract()
        path = '/staff/facilities/{facilityID}/products/{productID}/offering'
        for operation in document['paths'][path].values():
            self.assertEqual(operation['security'], [{'StaffSession': []}])
            origin = next(p for p in operation['parameters'] if p['name'] == 'Origin')
            self.assertTrue(origin['required'])
            self.assertEqual(origin['schema']['enum'], ['http://localhost:5174'])
        edit = document['paths'][path]['put']
        csrf = next(p for p in edit['parameters'] if p['name'] == 'X-Sauna-CSRF')
        self.assertTrue(csrf['required'])
        body = document['components']['schemas']['ProductOfferingRequest']
        self.assertFalse(body['additionalProperties'])
        self.assertEqual(set(body['required']), {
            'kind', 'capacity', 'minimumDurationMinutes', 'maximumDurationMinutes',
            'minimumNights', 'maximumNights', 'published'})
        self.assertEqual(set(body['properties']), set(body['required']))
