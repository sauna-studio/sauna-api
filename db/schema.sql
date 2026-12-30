-- Business schema source of truth; generate forward-only Atlas migrations.
-- Composite keys prevent cross-facility references. They are not authorization:
-- trusted tenant context and access policies are implemented in later work.
-- No private key, raw session secret, payment instrument, customer name or email is stored here.
CREATE TABLE public.facilities (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL,
    time_zone text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT facilities_name_valid CHECK (length(btrim(name)) BETWEEN 1 AND 200),
    CONSTRAINT facilities_time_zone_valid CHECK (length(btrim(time_zone)) BETWEEN 1 AND 64)
);

-- Global identity is independent of employee membership. Customers need not be
-- members of a facility to reserve. Passkey credentials are a later migration.
CREATE TABLE public.users (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.facility_memberships (
    facility_id uuid NOT NULL,
    user_id uuid NOT NULL,
    role text NOT NULL,
    status text NOT NULL DEFAULT 'active',
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (facility_id, user_id),
    CONSTRAINT facility_memberships_facility_fk FOREIGN KEY (facility_id) REFERENCES public.facilities (id),
    CONSTRAINT facility_memberships_user_fk FOREIGN KEY (user_id) REFERENCES public.users (id),
    CONSTRAINT facility_memberships_role_valid CHECK (role IN ('owner', 'manager', 'staff')),
    CONSTRAINT facility_memberships_status_valid CHECK (status IN ('active', 'revoked'))
);
CREATE INDEX facility_memberships_user_idx ON public.facility_memberships (user_id);

CREATE TABLE public.products (
    facility_id uuid NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    kind text NOT NULL,
    name text NOT NULL,
    published boolean NOT NULL DEFAULT false,
    currency text NOT NULL,
    unit_price_minor bigint NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (facility_id, id),
    CONSTRAINT products_facility_fk FOREIGN KEY (facility_id) REFERENCES public.facilities (id),
    CONSTRAINT products_kind_valid CHECK (kind IN ('private_sauna', 'shared_sauna', 'day_tent', 'overnight_tent')),
    CONSTRAINT products_name_valid CHECK (length(btrim(name)) BETWEEN 1 AND 200),
    CONSTRAINT products_currency_valid CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT products_price_valid CHECK (unit_price_minor >= 0)
);

-- The redundant kind key binds offer conditions to the product's current kind;
-- an unconstrained copied kind would allow inconsistent overnight conditions.
ALTER TABLE public.products ADD CONSTRAINT products_catalog_kind_unique UNIQUE (facility_id, id, kind);
CREATE TABLE public.product_offerings (
    facility_id uuid NOT NULL,
    product_id uuid NOT NULL,
    kind text NOT NULL,
    capacity integer NOT NULL,
    minimum_duration_minutes integer NOT NULL,
    maximum_duration_minutes integer NOT NULL,
    minimum_nights integer NOT NULL,
    maximum_nights integer NOT NULL,
    PRIMARY KEY (facility_id, product_id),
    CONSTRAINT product_offerings_product_kind_fk FOREIGN KEY (facility_id, product_id, kind) REFERENCES public.products (facility_id, id, kind),
    CONSTRAINT product_offerings_capacity_valid CHECK (capacity > 0),
    CONSTRAINT product_offerings_duration_valid CHECK (minimum_duration_minutes > 0 AND maximum_duration_minutes >= minimum_duration_minutes),
    CONSTRAINT product_offerings_nights_valid CHECK (
        (kind IN ('private_sauna','shared_sauna','day_tent') AND minimum_nights = 0 AND maximum_nights = 0) OR
        (kind = 'overnight_tent' AND minimum_nights > 0 AND maximum_nights >= minimum_nights)
    )
);

-- Product conditions and physical inventory capacity are distinct authorities.
ALTER TABLE public.product_offerings ADD CONSTRAINT product_offerings_kind_unique UNIQUE (facility_id, product_id, kind);
CREATE TABLE public.inventory_resources (
    facility_id uuid NOT NULL REFERENCES public.facilities(id),
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    kind text NOT NULL,
    name text NOT NULL,
    capacity integer NOT NULL,
    enabled boolean NOT NULL DEFAULT false,
    PRIMARY KEY (facility_id, id),
    UNIQUE (facility_id, id, kind),
    UNIQUE (facility_id, id, capacity),
    CONSTRAINT inventory_resources_kind_valid CHECK (kind IN ('sauna','tent')),
    -- BETWEEN leaves a false-positive Atlas CE diff; retain canonical form until sauna-api#66 is resolved.
    CONSTRAINT inventory_resources_name_valid CHECK (((length(name) >= 1) AND (length(name) <= 200)) AND (length(btrim(name)) > 0)),
    CONSTRAINT inventory_resources_capacity_valid CHECK (capacity > 0)
);
CREATE TABLE public.inventory_product_resources (
    facility_id uuid NOT NULL,
    product_id uuid NOT NULL,
    product_kind text NOT NULL,
    resource_id uuid NOT NULL,
    resource_kind text NOT NULL,
    PRIMARY KEY (facility_id, product_id, resource_id),
    UNIQUE (facility_id, product_id, resource_id, product_kind),
    CONSTRAINT inventory_product_offering_fk FOREIGN KEY (facility_id,product_id,product_kind) REFERENCES public.product_offerings(facility_id,product_id,kind),
    CONSTRAINT inventory_product_resource_fk FOREIGN KEY (facility_id,resource_id,resource_kind) REFERENCES public.inventory_resources(facility_id,id,kind),
    CONSTRAINT inventory_product_resource_kind_valid CHECK (
        (product_kind IN ('private_sauna','shared_sauna') AND resource_kind='sauna') OR
        (product_kind IN ('day_tent','overnight_tent') AND resource_kind='tent')
    )
);
CREATE TABLE public.inventory_claims (
    facility_id uuid NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    product_id uuid NOT NULL,
    product_kind text NOT NULL,
    resource_id uuid NOT NULL,
    resource_capacity integer NOT NULL,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    seat_slots int4range NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    released_at timestamptz,
    PRIMARY KEY (facility_id, id),
    CONSTRAINT inventory_claim_mapping_fk FOREIGN KEY (facility_id,product_id,resource_id,product_kind) REFERENCES public.inventory_product_resources(facility_id,product_id,resource_id,product_kind),
    CONSTRAINT inventory_claim_capacity_fk FOREIGN KEY (facility_id,resource_id,resource_capacity) REFERENCES public.inventory_resources(facility_id,id,capacity),
    CONSTRAINT inventory_claim_period_valid CHECK (isfinite(starts_at) AND isfinite(ends_at) AND starts_at < ends_at),
    CONSTRAINT inventory_claim_seats_valid CHECK (
        NOT isempty(seat_slots) AND (
            (product_kind='shared_sauna' AND NOT lower_inf(seat_slots) AND NOT upper_inf(seat_slots)
             AND lower(seat_slots)>=0 AND upper(seat_slots)<=resource_capacity
             AND upper(seat_slots)::bigint-lower(seat_slots)::bigint=1) OR
            (product_kind IN ('private_sauna','day_tent','overnight_tent') AND lower_inf(seat_slots) AND upper_inf(seat_slots))
        )
    ),
    CONSTRAINT inventory_claim_release_valid CHECK (isfinite(created_at) AND (released_at IS NULL OR (isfinite(released_at) AND released_at >= created_at))),
    CONSTRAINT inventory_claim_no_overlap EXCLUDE USING gist (
        facility_id extensions.gist_uuid_ops WITH =,
        resource_id extensions.gist_uuid_ops WITH =,
        tstzrange(starts_at,ends_at,'[)') WITH &&,
        seat_slots WITH &&
    ) WHERE (released_at IS NULL)
);

-- An offering without explicit sales rules and dated hours cannot be booked.
CREATE TABLE public.product_sales_rules (
    facility_id uuid NOT NULL,
    product_id uuid NOT NULL,
    kind text NOT NULL,
    slot_minutes integer,
    check_in_minute integer,
    check_out_minute integer,
    PRIMARY KEY (facility_id, product_id),
    CONSTRAINT sales_rule_offering_fk FOREIGN KEY (facility_id,product_id,kind)
        REFERENCES public.product_offerings(facility_id,product_id,kind),
    CONSTRAINT sales_rule_times_valid CHECK (
        (kind IN ('private_sauna','shared_sauna') AND slot_minutes IS NOT NULL
            AND slot_minutes > 0 AND slot_minutes <= 1440 AND check_in_minute IS NULL AND check_out_minute IS NULL) OR
        (kind='day_tent' AND slot_minutes IS NULL AND check_in_minute IS NULL AND check_out_minute IS NULL) OR
        (kind='overnight_tent' AND slot_minutes IS NULL
            AND check_in_minute IS NOT NULL AND check_in_minute >= 0 AND check_in_minute < 1440
            AND check_out_minute IS NOT NULL AND check_out_minute >= 0 AND check_out_minute < 1440)
    )
);

CREATE TABLE public.product_openings (
    facility_id uuid NOT NULL,
    product_id uuid NOT NULL,
    opens_at timestamptz NOT NULL,
    closes_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, product_id, opens_at),
    CONSTRAINT product_opening_rule_fk FOREIGN KEY (facility_id,product_id)
        REFERENCES public.product_sales_rules(facility_id,product_id),
    CONSTRAINT product_opening_hours_valid CHECK (
        isfinite(opens_at) AND isfinite(closes_at) AND opens_at < closes_at
        AND date_trunc('minute', opens_at, 'Asia/Tokyo') = opens_at
        AND date_trunc('minute', closes_at, 'Asia/Tokyo') = closes_at
        AND (closes_at AT TIME ZONE 'Asia/Tokyo') <= date_trunc('day', opens_at AT TIME ZONE 'Asia/Tokyo') + interval '1 day'
    )
);
CREATE UNIQUE INDEX product_opening_one_per_day ON public.product_openings
    (facility_id, product_id, ((opens_at AT TIME ZONE 'Asia/Tokyo')::date));

-- Expiry affects the search projection. Only releasing a claim removes its
-- exclusion, so the allocator must reconcile expired holds before reuse.
CREATE TABLE public.inventory_hold_expirations (
    facility_id uuid NOT NULL,
    claim_id uuid NOT NULL,
    expires_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, claim_id),
    CONSTRAINT inventory_hold_claim_fk FOREIGN KEY (facility_id,claim_id) REFERENCES public.inventory_claims(facility_id,id),
    CONSTRAINT inventory_hold_expiry_valid CHECK (isfinite(expires_at))
);

CREATE TABLE public.inventory_blocks (
    facility_id uuid NOT NULL REFERENCES public.facilities(id),
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    resource_id uuid,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    released_at timestamptz,
    PRIMARY KEY (facility_id, id),
    CONSTRAINT inventory_block_resource_fk FOREIGN KEY (facility_id,resource_id) REFERENCES public.inventory_resources(facility_id,id),
    CONSTRAINT inventory_block_period_valid CHECK (isfinite(starts_at) AND isfinite(ends_at) AND starts_at < ends_at),
    CONSTRAINT inventory_block_release_valid CHECK (released_at IS NULL OR isfinite(released_at)),
    CONSTRAINT inventory_block_release_identity UNIQUE (facility_id, id, released_at)
);
CREATE INDEX inventory_active_blocks_idx ON public.inventory_blocks(facility_id,resource_id,starts_at)
    WHERE released_at IS NULL;

CREATE TABLE public.inventory_block_registrations (
    facility_id uuid NOT NULL,
    block_id uuid NOT NULL,
    request_id uuid NOT NULL,
    user_id uuid NOT NULL REFERENCES public.users(id),
    reason text NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (facility_id, block_id),
    CONSTRAINT inventory_block_request_unique UNIQUE (facility_id, request_id),
    CONSTRAINT inventory_block_registration_fk FOREIGN KEY (facility_id, block_id)
        REFERENCES public.inventory_blocks (facility_id, id),
    CONSTRAINT inventory_block_reason_valid CHECK (reason IN ('maintenance', 'flood', 'weather', 'other')),
    CONSTRAINT inventory_block_registration_time CHECK (isfinite(recorded_at))
);

-- Referencing the release time keeps a recorded release from being moved or undone.
CREATE TABLE public.inventory_block_releases (
    facility_id uuid NOT NULL,
    block_id uuid NOT NULL,
    released_at timestamptz NOT NULL,
    user_id uuid NOT NULL REFERENCES public.users(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (facility_id, block_id),
    CONSTRAINT inventory_block_release_fk FOREIGN KEY (facility_id, block_id, released_at)
        REFERENCES public.inventory_blocks (facility_id, id, released_at),
    CONSTRAINT inventory_block_release_time CHECK (isfinite(recorded_at))
);

CREATE TABLE public.cart_quotes (
    facility_id uuid NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL,
    currency text NOT NULL,
    total_minor bigint NOT NULL,
    issued_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, id),
    CONSTRAINT cart_quotes_facility_fk FOREIGN KEY (facility_id) REFERENCES public.facilities (id),
    CONSTRAINT cart_quotes_user_fk FOREIGN KEY (user_id) REFERENCES public.users (id),
    CONSTRAINT cart_quotes_currency_valid CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT cart_quotes_total_valid CHECK (total_minor >= 0),
    CONSTRAINT cart_quotes_lifetime_valid CHECK (isfinite(issued_at) AND isfinite(expires_at) AND issued_at < expires_at)
);
CREATE INDEX cart_quotes_user_idx ON public.cart_quotes (user_id, facility_id);

-- Snapshots keep the prices at issue time. Current prices are checked on reuse.
CREATE TABLE public.cart_quote_items (
    facility_id uuid NOT NULL,
    quote_id uuid NOT NULL,
    position integer NOT NULL,
    product_id uuid NOT NULL,
    kind text NOT NULL,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    people integer NOT NULL,
    tents integer NOT NULL,
    unit_price_minor bigint NOT NULL,
    units bigint NOT NULL,
    total_minor bigint NOT NULL,
    PRIMARY KEY (facility_id, quote_id, position),
    CONSTRAINT cart_items_quote_fk FOREIGN KEY (facility_id, quote_id) REFERENCES public.cart_quotes (facility_id, id),
    CONSTRAINT cart_items_product_fk FOREIGN KEY (facility_id, product_id) REFERENCES public.products (facility_id, id),
    CONSTRAINT cart_items_position_valid CHECK (position BETWEEN 0 AND 15),
    CONSTRAINT cart_items_period_valid CHECK (
        isfinite(starts_at) AND isfinite(ends_at) AND starts_at < ends_at
        AND date_trunc('minute', starts_at, 'UTC') = starts_at
        AND date_trunc('minute', ends_at, 'UTC') = ends_at
        AND ends_at - starts_at <= interval '366 days'
    ),
    CONSTRAINT cart_items_people_valid CHECK (people > 0),
    CONSTRAINT cart_items_tents_valid CHECK (
        (kind IN ('private_sauna', 'shared_sauna') AND tents = 0)
        OR (kind IN ('day_tent', 'overnight_tent') AND tents > 0)
    ),
    CONSTRAINT cart_items_total_valid CHECK (
        unit_price_minor >= 0 AND units > 0 AND total_minor >= 0
        AND unit_price_minor::numeric * units = total_minor
    )
);
CREATE INDEX cart_items_product_idx ON public.cart_quote_items (facility_id, product_id);

-- A facility and quote ID alone would allow another customer's quote to be held.
CREATE UNIQUE INDEX cart_quotes_owner_idx ON public.cart_quotes (facility_id, id, user_id);
CREATE TABLE public.inventory_holds (
    facility_id uuid NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL,
    quote_id uuid NOT NULL,
    request_id uuid NOT NULL,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    state text NOT NULL DEFAULT 'held',
    PRIMARY KEY (facility_id, id),
    CONSTRAINT inventory_holds_request_unique UNIQUE (facility_id, user_id, request_id),
    CONSTRAINT inventory_holds_quote_unique UNIQUE (facility_id, quote_id),
    CONSTRAINT inventory_holds_quote_identity UNIQUE (facility_id, id, quote_id),
    CONSTRAINT inventory_holds_owner_fk FOREIGN KEY (facility_id, quote_id, user_id)
        REFERENCES public.cart_quotes (facility_id, id, user_id),
    CONSTRAINT inventory_holds_time_valid CHECK (isfinite(created_at) AND isfinite(expires_at) AND created_at < expires_at),
    CONSTRAINT inventory_holds_state_valid CHECK (state IN ('held', 'pending_payment', 'confirmed', 'expired', 'cancelled'))
);
CREATE INDEX inventory_holds_expiry_idx ON public.inventory_holds (facility_id, expires_at) WHERE state = 'held';
CREATE UNIQUE INDEX inventory_holds_active_user_idx ON public.inventory_holds (facility_id, user_id)
    WHERE state IN ('held', 'pending_payment');

CREATE TABLE public.inventory_hold_claims (
    facility_id uuid NOT NULL,
    hold_id uuid NOT NULL,
    quote_id uuid NOT NULL,
    position integer NOT NULL,
    claim_id uuid NOT NULL,
    PRIMARY KEY (facility_id, claim_id),
    CONSTRAINT hold_claims_hold_fk FOREIGN KEY (facility_id, hold_id, quote_id)
        REFERENCES public.inventory_holds (facility_id, id, quote_id),
    CONSTRAINT hold_claims_item_fk FOREIGN KEY (facility_id, quote_id, position)
        REFERENCES public.cart_quote_items (facility_id, quote_id, position),
    CONSTRAINT hold_claims_claim_fk FOREIGN KEY (facility_id, claim_id)
        REFERENCES public.inventory_claims (facility_id, id)
);
CREATE INDEX hold_claims_hold_idx ON public.inventory_hold_claims (facility_id, hold_id, position);

-- Reservation and payment state transitions require transaction/application rules.
CREATE TABLE public.reservations (
    facility_id uuid NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL,
    status text NOT NULL DEFAULT 'draft',
    currency text NOT NULL,
    total_minor bigint NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (facility_id, id),
    CONSTRAINT reservations_facility_fk FOREIGN KEY (facility_id) REFERENCES public.facilities (id),
    CONSTRAINT reservations_user_fk FOREIGN KEY (user_id) REFERENCES public.users (id),
    CONSTRAINT reservations_status_valid CHECK (status IN ('draft', 'pending_payment', 'confirmed', 'cancelled', 'expired')),
    CONSTRAINT reservations_currency_valid CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT reservations_total_valid CHECK (total_minor >= 0)
);
CREATE INDEX reservations_user_idx ON public.reservations (user_id, facility_id);

CREATE TABLE public.facility_cancellation_policies (
    facility_id uuid NOT NULL REFERENCES public.facilities(id),
    effective_at timestamptz NOT NULL,
    customer_rule text NOT NULL,
    closure_rule text NOT NULL,
    PRIMARY KEY (facility_id, effective_at),
    UNIQUE (facility_id, effective_at, customer_rule, closure_rule),
    CONSTRAINT cancellation_effective_valid CHECK (isfinite(effective_at)),
    CONSTRAINT cancellation_customer_valid CHECK (customer_rule IN ('before_start','at_least_24_hours_before','manual_review')),
    CONSTRAINT cancellation_closure_valid CHECK (closure_rule IN ('full_refund','manual_review'))
);

CREATE UNIQUE INDEX reservations_owner_time_idx ON public.reservations (facility_id, id, user_id, created_at);
CREATE TABLE public.reservation_cancellation_terms (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    user_id uuid NOT NULL,
    reservation_created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
    policy_effective_at timestamptz,
    customer_rule text,
    closure_rule text,
    PRIMARY KEY (facility_id, reservation_id),
    CONSTRAINT cancellation_booking_fk FOREIGN KEY (facility_id, reservation_id, user_id, reservation_created_at)
        REFERENCES public.reservations (facility_id, id, user_id, created_at),
    CONSTRAINT cancellation_policy_fk FOREIGN KEY (facility_id, policy_effective_at, customer_rule, closure_rule)
        REFERENCES public.facility_cancellation_policies (facility_id, effective_at, customer_rule, closure_rule),
    CONSTRAINT cancellation_terms_valid CHECK (
        isfinite(reservation_created_at) AND (
            (policy_effective_at IS NULL AND customer_rule IS NULL AND closure_rule IS NULL)
            OR (policy_effective_at IS NOT NULL AND policy_effective_at <= reservation_created_at
                AND customer_rule IS NOT NULL AND closure_rule IS NOT NULL)
        )
    )
);

-- Currency is inherited from the parent reservation. The product reference is
-- for identity only: historic quoted prices must not follow current catalog edits.
CREATE TABLE public.reservation_items (
    facility_id uuid NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    reservation_id uuid NOT NULL,
    product_id uuid NOT NULL,
    product_name_snapshot text NOT NULL,
    quantity integer NOT NULL,
    unit_price_minor bigint NOT NULL,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (facility_id, id),
    CONSTRAINT reservation_items_reservation_fk FOREIGN KEY (facility_id, reservation_id) REFERENCES public.reservations (facility_id, id),
    CONSTRAINT reservation_items_product_fk FOREIGN KEY (facility_id, product_id) REFERENCES public.products (facility_id, id),
    CONSTRAINT reservation_items_name_valid CHECK (length(btrim(product_name_snapshot)) BETWEEN 1 AND 200),
    CONSTRAINT reservation_items_quantity_valid CHECK (quantity > 0),
    CONSTRAINT reservation_items_price_valid CHECK (unit_price_minor >= 0),
    CONSTRAINT reservation_items_time_valid CHECK (isfinite(starts_at) AND isfinite(ends_at) AND starts_at < ends_at)
);
CREATE INDEX reservation_items_reservation_idx ON public.reservation_items (facility_id, reservation_id);
CREATE INDEX reservation_items_product_idx ON public.reservation_items (facility_id, product_id);

-- Older drafts have no hold. A separate link preserves them without inventing
-- a quote, payment state, or customer authorization for those records.
CREATE UNIQUE INDEX inventory_holds_owner_idx ON public.inventory_holds (facility_id, id, user_id);
CREATE UNIQUE INDEX reservations_owner_status_idx ON public.reservations (facility_id, id, user_id, status);
CREATE TABLE public.reservation_holds (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    user_id uuid NOT NULL,
    hold_id uuid NOT NULL,
    reservation_status text NOT NULL,
    payment_status text NOT NULL DEFAULT 'not_started',
    PRIMARY KEY (facility_id, reservation_id),
    CONSTRAINT reservation_holds_hold_unique UNIQUE (facility_id, hold_id),
    CONSTRAINT reservation_holds_owner_fk FOREIGN KEY (facility_id, hold_id, user_id)
        REFERENCES public.inventory_holds (facility_id, id, user_id),
    CONSTRAINT reservation_holds_reservation_fk FOREIGN KEY (facility_id, reservation_id, user_id, reservation_status)
        REFERENCES public.reservations (facility_id, id, user_id, status) ON UPDATE CASCADE,
    CONSTRAINT reservation_holds_payment_valid CHECK (payment_status IN ('not_started', 'initiated', 'paid')),
    CONSTRAINT reservation_holds_confirmation_valid CHECK (reservation_status <> 'confirmed' OR payment_status = 'paid'),
    CONSTRAINT reservation_holds_release_valid CHECK (reservation_status NOT IN ('cancelled', 'expired') OR payment_status = 'not_started')
);

CREATE UNIQUE INDEX reservation_items_parent_idx ON public.reservation_items (facility_id, reservation_id, id);
CREATE TABLE public.reservation_item_positions (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    item_id uuid NOT NULL,
    position integer NOT NULL,
    PRIMARY KEY (facility_id, reservation_id, position),
    CONSTRAINT reservation_positions_item_unique UNIQUE (facility_id, item_id),
    CONSTRAINT reservation_positions_parent_fk FOREIGN KEY (facility_id, reservation_id)
        REFERENCES public.reservation_holds (facility_id, reservation_id),
    CONSTRAINT reservation_positions_item_fk FOREIGN KEY (facility_id, reservation_id, item_id)
        REFERENCES public.reservation_items (facility_id, reservation_id, id),
    CONSTRAINT reservation_positions_range_valid CHECK (position BETWEEN 0 AND 15)
);

-- The external checkout can outlive the hold. Never release the reservation
-- solely because its local deadline passed while payment can still succeed.
CREATE TABLE public.checkout_attempts (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    user_id uuid NOT NULL,
    reservation_status text NOT NULL,
    create_key uuid NOT NULL,
    refund_key uuid NOT NULL,
    currency text NOT NULL,
    total_minor bigint NOT NULL,
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL,
    state text NOT NULL DEFAULT 'creating',
    session_id text,
    payment_id text,
    paid_at timestamptz,
    refund_id text,
    refund_started_at timestamptz,
    PRIMARY KEY (facility_id, reservation_id),
    CONSTRAINT checkout_create_key_unique UNIQUE (create_key),
    CONSTRAINT checkout_refund_key_unique UNIQUE (refund_key),
    CONSTRAINT checkout_session_unique UNIQUE (session_id),
    CONSTRAINT checkout_payment_unique UNIQUE (payment_id),
    CONSTRAINT checkout_refund_unique UNIQUE (refund_id),
    CONSTRAINT checkout_hold_fk FOREIGN KEY (facility_id, reservation_id)
        REFERENCES public.reservation_holds (facility_id, reservation_id),
    CONSTRAINT checkout_reservation_fk FOREIGN KEY (facility_id, reservation_id, user_id, reservation_status)
        REFERENCES public.reservations (facility_id, id, user_id, status) ON UPDATE CASCADE,
    CONSTRAINT checkout_keys_distinct CHECK (create_key <> refund_key),
    CONSTRAINT checkout_amount_valid CHECK (currency ~ '^[A-Z]{3}$' AND total_minor > 0),
    CONSTRAINT checkout_times_valid CHECK (isfinite(created_at) AND isfinite(expires_at) AND created_at < expires_at),
    CONSTRAINT checkout_state_valid CHECK (
        state IN ('creating','open','payment_unresolved','paid_on_time','refunding','refund_pending','refund_failed','refunded','expired')
    ),
    CONSTRAINT checkout_release_valid CHECK (
        reservation_status = 'pending_payment'
        OR (reservation_status = 'confirmed' AND state = 'paid_on_time')
        OR (reservation_status = 'expired' AND state IN ('expired','refunded'))
    ),
    CONSTRAINT checkout_session_valid CHECK ((state = 'creating') = (session_id IS NULL)),
    CONSTRAINT checkout_payment_valid CHECK (
        (state IN ('creating','open','expired') AND payment_id IS NULL AND paid_at IS NULL)
        OR (state = 'payment_unresolved' AND paid_at IS NULL)
        OR (payment_id IS NOT NULL AND paid_at IS NOT NULL AND isfinite(paid_at) AND (
            (state = 'paid_on_time' AND paid_at < expires_at)
            OR (state IN ('refunding','refund_pending','refund_failed','refunded') AND paid_at >= expires_at)
        ))
    ),
    CONSTRAINT checkout_refund_valid CHECK (
        (state = 'refund_failed' OR (state IN ('refund_pending','refunded')) = (refund_id IS NOT NULL))
        AND (state IN ('refunding','refund_pending','refund_failed','refunded')) = (refund_started_at IS NOT NULL)
        AND (refund_started_at IS NULL OR (isfinite(refund_started_at) AND refund_started_at >= expires_at))
    ),
    CONSTRAINT checkout_identifiers_valid CHECK (
        (session_id IS NULL OR session_id ~ '^[a-zA-Z0-9_-]{1,255}$')
        AND (payment_id IS NULL OR payment_id ~ '^[a-zA-Z0-9_-]{1,255}$')
        AND (refund_id IS NULL OR refund_id ~ '^[a-zA-Z0-9_-]{1,255}$')
    )
);

-- A list can report completion before an individual read verifies the
-- session. This signal only prevents release and never establishes payment.
CREATE TABLE public.checkout_completion_observations (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    observed_at timestamptz NOT NULL DEFAULT statement_timestamp(),
    PRIMARY KEY (facility_id, reservation_id),
    CONSTRAINT checkout_observation_attempt_fk FOREIGN KEY (facility_id, reservation_id)
        REFERENCES public.checkout_attempts (facility_id, reservation_id),
    CONSTRAINT checkout_observation_time_valid CHECK (isfinite(observed_at))
);

-- Separate references to a booking and a session could point at two different
-- checkouts. A receipt must keep its original target even after a full refund.
CREATE UNIQUE INDEX checkout_session_target_idx ON public.checkout_attempts (facility_id, reservation_id, session_id);
CREATE TABLE public.checkout_event_receipts (
    event_id text PRIMARY KEY,
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    session_id text NOT NULL,
    event_type text NOT NULL,
    paid boolean NOT NULL,
    payment_id text,
    received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    recovered boolean NOT NULL DEFAULT false,
    CONSTRAINT checkout_recovery_paid CHECK (NOT recovered OR paid),
    CONSTRAINT checkout_receipt_target_fk FOREIGN KEY (facility_id, reservation_id, session_id)
        REFERENCES public.checkout_attempts (facility_id, reservation_id, session_id),
    CONSTRAINT checkout_receipt_identifiers_valid CHECK (
        event_id ~ '^evt_[a-zA-Z0-9_-]{1,251}$'
        AND session_id ~ '^cs_test_[a-zA-Z0-9_-]{1,247}$'
        AND (payment_id IS NULL OR payment_id ~ '^pi_[a-zA-Z0-9_-]{1,252}$')
    ),
    CONSTRAINT checkout_receipt_payment_valid CHECK (
        (NOT paid OR payment_id IS NOT NULL)
        AND (event_type = 'checkout.session.completed'
             OR (paid AND event_type = 'checkout.session.async_payment_succeeded')
             OR (NOT paid AND event_type IN ('checkout.session.async_payment_failed', 'checkout.session.expired')))
    )
);
CREATE INDEX checkout_receipt_target_idx ON public.checkout_event_receipts (facility_id, reservation_id);

-- A role can be dropped and recreated under the same name. Resolve its
-- current OID and exact name at every use, including pooled connections.
CREATE TABLE public.checkout_confirmation_roles (
    role_oid bigint PRIMARY KEY,
    role_name text NOT NULL UNIQUE,
    facility_id uuid NOT NULL REFERENCES public.facilities (id),
    enabled boolean NOT NULL DEFAULT false,
    CONSTRAINT confirmation_role_oid_valid CHECK (role_oid BETWEEN 1 AND 4294967295),
    CONSTRAINT confirmation_role_name_valid CHECK (octet_length(role_name) BETWEEN 1 AND 63)
);
CREATE INDEX confirmation_roles_facility_idx ON public.checkout_confirmation_roles (facility_id);

-- The normal app can write both a receipt and an attempt. The independent
-- confirmer must bind its own verification to their exact payment facts.
CREATE UNIQUE INDEX checkout_paid_receipt_idx ON public.checkout_event_receipts
    (facility_id, reservation_id, event_id, session_id, payment_id, paid);
CREATE UNIQUE INDEX checkout_paid_attempt_idx ON public.checkout_attempts
    (facility_id, reservation_id, session_id, payment_id, currency, total_minor, created_at, expires_at, paid_at);
CREATE UNIQUE INDEX reservation_confirmed_amount_idx ON public.reservations
    (facility_id, id, status, currency, total_minor);
CREATE TABLE public.checkout_confirmation_history (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    kind text NOT NULL,
    event_id text NOT NULL,
    session_id text NOT NULL,
    payment_id text NOT NULL,
    paid boolean NOT NULL DEFAULT true,
    currency text NOT NULL,
    total_minor bigint NOT NULL,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    paid_at timestamptz NOT NULL,
    reservation_status text,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (facility_id, reservation_id, kind),
    CONSTRAINT confirmation_receipt_fk FOREIGN KEY (facility_id, reservation_id, event_id, session_id, payment_id, paid)
        REFERENCES public.checkout_event_receipts (facility_id, reservation_id, event_id, session_id, payment_id, paid),
    CONSTRAINT confirmation_attempt_fk FOREIGN KEY (facility_id, reservation_id, session_id, payment_id, currency, total_minor, created_at, expires_at, paid_at)
        REFERENCES public.checkout_attempts (facility_id, reservation_id, session_id, payment_id, currency, total_minor, created_at, expires_at, paid_at),
    CONSTRAINT confirmation_status_fk FOREIGN KEY (facility_id, reservation_id, reservation_status, currency, total_minor)
        REFERENCES public.reservations (facility_id, id, status, currency, total_minor),
    -- A refund or dispute can surface on either side of a concurrent commit.
    -- Only a confirmation must pin the final, paid reservation status.
    CONSTRAINT confirmation_kind_valid CHECK (
        (kind = 'confirmed' AND reservation_status IS NOT DISTINCT FROM 'confirmed')
        OR (kind IN ('refund_observed','dispute_observed') AND reservation_status IS NULL)
    ),
    CONSTRAINT confirmation_payment_valid CHECK (
        paid AND paid_at >= date_trunc('second', created_at) AND paid_at < expires_at
        AND isfinite(recorded_at) AND paid_at <= recorded_at
    )
);

-- A charge must remain the same across retries. Seeing an existing refund
-- independently blocks new submissions, even if a later list is stale.
CREATE TABLE public.checkout_refund_evidence (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    kind text NOT NULL,
    charge_digest bytea,
    recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
    PRIMARY KEY (facility_id, reservation_id, kind),
    CONSTRAINT checkout_evidence_charge_unique UNIQUE (charge_digest),
    CONSTRAINT checkout_evidence_attempt_fk FOREIGN KEY (facility_id, reservation_id)
        REFERENCES public.checkout_attempts (facility_id, reservation_id),
    CONSTRAINT checkout_evidence_kind_valid CHECK (
        (kind = 'charge' AND charge_digest IS NOT NULL AND octet_length(charge_digest) = 32)
        OR (kind = 'observed' AND charge_digest IS NULL)
    ),
    CONSTRAINT checkout_evidence_time_valid CHECK (isfinite(recorded_at))
);

CREATE TABLE public.checkout_refund_history (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    previous_state text NOT NULL,
    state text NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (facility_id, reservation_id, state),
    CONSTRAINT checkout_history_attempt_fk FOREIGN KEY (facility_id, reservation_id)
        REFERENCES public.checkout_attempts (facility_id, reservation_id),
    CONSTRAINT checkout_history_transition_valid CHECK (
        (previous_state IN ('open','payment_unresolved') AND state = 'refunding')
        OR (previous_state = 'refunding' AND state IN ('refund_pending','refunded','refund_failed'))
        OR (previous_state = 'refund_pending' AND state IN ('refunded','refund_failed'))
    ),
    CONSTRAINT checkout_history_time_valid CHECK (isfinite(recorded_at))
);
-- Distinct terminal states would both fit the primary key.
CREATE UNIQUE INDEX checkout_history_one_outcome_idx ON public.checkout_refund_history (facility_id, reservation_id)
    WHERE state IN ('refunded','refund_failed');

CREATE TABLE public.passkey_request_windows (
    profile text PRIMARY KEY,
    started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    attempts integer NOT NULL DEFAULT 0,
    CONSTRAINT passkey_window_profile_valid CHECK (profile IN ('customer', 'staff')),
    CONSTRAINT passkey_window_time_valid CHECK (isfinite(started_at)),
    CONSTRAINT passkey_window_attempts_valid CHECK (attempts BETWEEN 0 AND 240)
);

-- Public WebAuthn challenge state, not a credential or authenticated session.
-- The browser's independent flow secret is stored only as a SHA-256 digest.
CREATE TABLE public.webauthn_challenges (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    challenge bytea NOT NULL,
    binding_hash bytea NOT NULL,
    rp_id text NOT NULL,
    origin text NOT NULL,
    purpose text NOT NULL,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    consumed_at timestamptz,
    CONSTRAINT webauthn_challenge_length CHECK (octet_length(challenge) = 32),
    CONSTRAINT webauthn_binding_length CHECK (octet_length(binding_hash) = 32),
    CONSTRAINT webauthn_rp_length CHECK (length(rp_id) BETWEEN 1 AND 253),
    CONSTRAINT webauthn_origin_length CHECK (length(origin) BETWEEN 1 AND 2048),
    CONSTRAINT webauthn_purpose_valid CHECK (purpose IN ('registration', 'authentication')),
    CONSTRAINT webauthn_expiry_valid CHECK (isfinite(created_at) AND isfinite(expires_at) AND expires_at > created_at AND expires_at <= created_at + interval '5 minutes'),
    CONSTRAINT webauthn_consumed_valid CHECK (consumed_at IS NULL OR (isfinite(consumed_at) AND consumed_at >= created_at AND consumed_at < expires_at))
);
CREATE INDEX webauthn_challenges_expiry_idx ON public.webauthn_challenges (expires_at);

-- Global account handles are opaque server-generated bytes, never email/Google IDs.
CREATE TABLE public.passkey_accounts (
    user_id uuid PRIMARY KEY REFERENCES public.users(id),
    user_handle bytea NOT NULL UNIQUE,
    CONSTRAINT passkey_account_handle_length CHECK (octet_length(user_handle) = 32),
    UNIQUE (user_id, user_handle)
);
CREATE TABLE public.passkey_registration_intents (
    challenge_id uuid PRIMARY KEY REFERENCES public.webauthn_challenges(id),
    user_id uuid NOT NULL UNIQUE,
    user_handle bytea NOT NULL UNIQUE,
    CONSTRAINT passkey_intent_handle_length CHECK (octet_length(user_handle) = 32)
);
CREATE TABLE public.passkey_credentials (
    id bytea PRIMARY KEY,
    user_id uuid NOT NULL,
    user_handle bytea NOT NULL,
    public_key_cose bytea NOT NULL,
    sign_count bigint NOT NULL,
    backup_eligible boolean NOT NULL,
    is_backed_up boolean NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    last_used_at timestamptz,
    revoked_at timestamptz,
    UNIQUE (user_id, id),
    CONSTRAINT passkey_credential_owner_fk FOREIGN KEY (user_id,user_handle) REFERENCES public.passkey_accounts(user_id,user_handle),
    CONSTRAINT passkey_credential_id_length CHECK (octet_length(id) BETWEEN 1 AND 1023),
    CONSTRAINT passkey_key_length CHECK (octet_length(public_key_cose) BETWEEN 1 AND 512),
    CONSTRAINT passkey_counter_range CHECK (sign_count BETWEEN 0 AND 4294967295),
    CONSTRAINT passkey_backup_flags CHECK (NOT is_backed_up OR backup_eligible),
    CONSTRAINT passkey_credential_times CHECK (isfinite(created_at) AND (last_used_at IS NULL OR isfinite(last_used_at)) AND (revoked_at IS NULL OR isfinite(revoked_at)))
);
CREATE TABLE public.auth_sessions (
    token_hash bytea PRIMARY KEY,
    user_id uuid NOT NULL,
    credential_id bytea NOT NULL,
    origin text NOT NULL,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz,
    CONSTRAINT auth_session_credential_owner_fk FOREIGN KEY (user_id,credential_id) REFERENCES public.passkey_credentials(user_id,id),
    CONSTRAINT auth_session_hash_length CHECK (octet_length(token_hash) = 32),
    CONSTRAINT auth_session_origin CHECK (origin IN ('http://localhost:5173','http://localhost:5174')),
    CONSTRAINT auth_session_expiry CHECK (isfinite(created_at) AND isfinite(expires_at) AND expires_at > created_at AND expires_at <= created_at + interval '1 day'),
    CONSTRAINT auth_session_revocation CHECK (revoked_at IS NULL OR (isfinite(revoked_at) AND revoked_at >= created_at))
);
CREATE INDEX auth_sessions_user_idx ON public.auth_sessions(user_id);
CREATE INDEX auth_sessions_expiry_idx ON public.auth_sessions(expires_at);

ALTER TABLE public.auth_sessions ADD CONSTRAINT auth_session_user_hash_unique UNIQUE (user_id, token_hash);
CREATE TABLE public.passkey_management_intents (
    id uuid PRIMARY KEY,
    user_id uuid NOT NULL REFERENCES public.passkey_accounts(user_id),
    session_hash bytea NOT NULL,
    rp_id text NOT NULL,
    origin text NOT NULL,
    action text NOT NULL,
    target_credential_id bytea,
    challenge bytea NOT NULL,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    consumed_at timestamptz,
    authorization_credential_id bytea,
    authorized_at timestamptz,
    registration_challenge bytea,
    registration_consumed_at timestamptz,
    CONSTRAINT passkey_management_session_owner_fk FOREIGN KEY (user_id,session_hash) REFERENCES public.auth_sessions(user_id,token_hash),
    CONSTRAINT passkey_management_target_owner_fk FOREIGN KEY (user_id,target_credential_id) REFERENCES public.passkey_credentials(user_id,id),
    CONSTRAINT passkey_management_authorizer_owner_fk FOREIGN KEY (user_id,authorization_credential_id) REFERENCES public.passkey_credentials(user_id,id),
    CONSTRAINT passkey_management_action CHECK (action IN ('add','revoke')),
    CONSTRAINT passkey_management_target CHECK ((action='add' AND target_credential_id IS NULL) OR (action='revoke' AND target_credential_id IS NOT NULL)),
    CONSTRAINT passkey_management_hash CHECK (octet_length(session_hash)=32),
    CONSTRAINT passkey_management_nonce CHECK (octet_length(challenge)=32 AND (registration_challenge IS NULL OR octet_length(registration_challenge)=32)),
    CONSTRAINT passkey_management_rp CHECK (rp_id='localhost' AND origin IN ('http://localhost:5173','http://localhost:5174')),
    CONSTRAINT passkey_management_expiry CHECK (isfinite(created_at) AND isfinite(expires_at) AND expires_at>created_at AND expires_at<=created_at+interval '5 minutes'),
    CONSTRAINT passkey_management_consumed CHECK (consumed_at IS NULL OR (isfinite(consumed_at) AND consumed_at>=created_at AND consumed_at<expires_at)),
    CONSTRAINT passkey_management_authorization CHECK (
        (authorized_at IS NULL AND authorization_credential_id IS NULL AND registration_challenge IS NULL) OR
        (authorized_at IS NOT NULL AND isfinite(authorized_at) AND authorization_credential_id IS NOT NULL AND consumed_at IS NOT NULL AND authorized_at>=consumed_at AND authorized_at<expires_at AND ((action='add' AND registration_challenge IS NOT NULL) OR (action='revoke' AND registration_challenge IS NULL AND authorization_credential_id<>target_credential_id)))
    ),
    CONSTRAINT passkey_management_registration_consumed CHECK (registration_consumed_at IS NULL OR (action='add' AND authorized_at IS NOT NULL AND isfinite(registration_consumed_at) AND registration_consumed_at>=authorized_at AND registration_consumed_at<expires_at))
);
CREATE INDEX passkey_management_expiry_idx ON public.passkey_management_intents(expires_at);
CREATE TABLE public.workspace_employment_rechecks (
    facility_id uuid NOT NULL,
    user_id uuid NOT NULL,
    directory_user_id text NOT NULL,
    customer_id text NOT NULL,
    group_id text NOT NULL,
    next_check_at timestamptz NOT NULL DEFAULT now(),
    claim_token uuid,
    claimed_until timestamptz,
    PRIMARY KEY (facility_id, user_id),
    CONSTRAINT workspace_rechecks_membership_fk FOREIGN KEY (facility_id, user_id)
        REFERENCES public.facility_memberships (facility_id, user_id) ON DELETE CASCADE,
    CONSTRAINT workspace_rechecks_directory_id_valid CHECK (directory_user_id ~ '^[A-Za-z0-9_-]{1,128}$'),
    CONSTRAINT workspace_rechecks_customer_id_valid CHECK (customer_id ~ '^[A-Za-z0-9_-]{1,128}$'),
    CONSTRAINT workspace_rechecks_group_id_valid CHECK (group_id ~ '^[A-Za-z0-9_-]{1,128}$'),
    CONSTRAINT workspace_rechecks_claim_pair CHECK ((claim_token IS NULL) = (claimed_until IS NULL))
);
CREATE INDEX workspace_rechecks_due_idx ON public.workspace_employment_rechecks (next_check_at, facility_id, user_id);

CREATE TABLE public.workspace_employment_revocation_audit (
    claim_token uuid PRIMARY KEY,
    facility_id uuid NOT NULL,
    user_id uuid NOT NULL,
    revoked_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- A later cancellation cannot rewrite the fact that payment was confirmed.
CREATE UNIQUE INDEX cancellation_confirmation_idx ON public.checkout_confirmation_history
    (facility_id, reservation_id, kind, payment_id, currency, total_minor, created_at, expires_at, recorded_at);
CREATE UNIQUE INDEX cancellation_terms_idx ON public.reservation_cancellation_terms
    (facility_id, reservation_id, user_id, reservation_created_at, policy_effective_at, customer_rule);
CREATE UNIQUE INDEX cancellation_item_idx ON public.reservation_items
    (facility_id, reservation_id, id, starts_at);
CREATE UNIQUE INDEX cancellation_hold_idx ON public.reservation_holds
    (facility_id, reservation_id, hold_id);

CREATE TABLE public.reservation_cancellations (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    request_id uuid NOT NULL UNIQUE,
    user_id uuid NOT NULL,
    hold_id uuid NOT NULL,
    confirmation_kind text NOT NULL DEFAULT 'confirmed',
    payment_id text NOT NULL,
    currency text NOT NULL,
    total_minor bigint NOT NULL,
    reservation_created_at timestamptz NOT NULL,
    checkout_created_at timestamptz NOT NULL,
    hold_expires_at timestamptz NOT NULL,
    confirmed_at timestamptz NOT NULL,
    policy_effective_at timestamptz NOT NULL,
    customer_rule text NOT NULL,
    first_item_id uuid NOT NULL,
    first_use_at timestamptz NOT NULL,
    accepted_at timestamptz NOT NULL,
    fee_minor bigint NOT NULL,
    refund_minor bigint NOT NULL,
    -- Both are set when the facility cancels. user_id is always the person who booked.
    decided_by uuid REFERENCES public.users (id),
    closure_reason text,
    PRIMARY KEY (facility_id, reservation_id),
    UNIQUE (facility_id, reservation_id, request_id, hold_id),
    UNIQUE (facility_id, reservation_id, request_id, refund_minor, accepted_at),
    CONSTRAINT cancellation_payment_fk FOREIGN KEY
        (facility_id, reservation_id, confirmation_kind, payment_id, currency, total_minor, checkout_created_at, hold_expires_at, confirmed_at)
        REFERENCES public.checkout_confirmation_history
        (facility_id, reservation_id, kind, payment_id, currency, total_minor, created_at, expires_at, recorded_at),
    CONSTRAINT cancellation_terms_fk FOREIGN KEY
        (facility_id, reservation_id, user_id, reservation_created_at, policy_effective_at, customer_rule)
        REFERENCES public.reservation_cancellation_terms
        (facility_id, reservation_id, user_id, reservation_created_at, policy_effective_at, customer_rule),
    CONSTRAINT cancellation_item_fk FOREIGN KEY (facility_id, reservation_id, first_item_id, first_use_at)
        REFERENCES public.reservation_items (facility_id, reservation_id, id, starts_at),
    CONSTRAINT cancellation_position_fk FOREIGN KEY (facility_id, first_item_id)
        REFERENCES public.reservation_item_positions (facility_id, item_id),
    CONSTRAINT cancellation_hold_fk FOREIGN KEY (facility_id, reservation_id, hold_id)
        REFERENCES public.reservation_holds (facility_id, reservation_id, hold_id),
    CONSTRAINT cancellation_source_valid CHECK (
        confirmation_kind = 'confirmed' AND customer_rule IN ('before_start', 'at_least_24_hours_before')
    ),
    CONSTRAINT cancellation_time_valid CHECK (
        isfinite(accepted_at) AND confirmed_at <= accepted_at AND accepted_at < first_use_at
        AND reservation_created_at <= checkout_created_at AND checkout_created_at <= confirmed_at
        AND hold_expires_at <= first_use_at AND policy_effective_at <= reservation_created_at
        AND date_trunc('minute', first_use_at, 'UTC') = first_use_at
    ),
    CONSTRAINT cancellation_price_valid CHECK (
        total_minor > 0 AND CASE
            WHEN decided_by IS NOT NULL OR customer_rule = 'before_start'
                OR first_use_at - accepted_at >= interval '24 hours'
                THEN fee_minor = 0 AND refund_minor = total_minor
            ELSE fee_minor = total_minor AND refund_minor = 0
        END
    ),
    CONSTRAINT cancellation_decision_valid CHECK (
        (decided_by IS NULL) = (closure_reason IS NULL)
        AND (decided_by IS NULL OR decided_by <> user_id)
        AND (closure_reason IS NULL OR closure_reason IN ('maintenance', 'flood', 'weather', 'other'))
    )
);

CREATE TABLE public.cancellation_refund_starts (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    request_id uuid NOT NULL,
    refund_minor bigint NOT NULL,
    accepted_at timestamptz NOT NULL,
    refund_key uuid NOT NULL UNIQUE,
    started_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, reservation_id),
    UNIQUE (facility_id, reservation_id, request_id, refund_minor, refund_key, started_at),
    CONSTRAINT refund_start_cancellation_fk FOREIGN KEY
        (facility_id, reservation_id, request_id, refund_minor, accepted_at)
        REFERENCES public.reservation_cancellations
        (facility_id, reservation_id, request_id, refund_minor, accepted_at),
    CONSTRAINT cancellation_refund_start_valid CHECK (
        refund_minor > 0 AND refund_key <> request_id AND isfinite(started_at) AND accepted_at <= started_at
    )
);

CREATE TABLE public.cancellation_refund_results (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    request_id uuid NOT NULL,
    refund_minor bigint NOT NULL,
    accepted_at timestamptz NOT NULL,
    result text NOT NULL,
    refund_key uuid,
    started_at timestamptz,
    refund_id text UNIQUE,
    resolved_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, reservation_id),
    UNIQUE (facility_id, reservation_id, request_id, resolved_at),
    CONSTRAINT refund_result_cancellation_fk FOREIGN KEY
        (facility_id, reservation_id, request_id, refund_minor, accepted_at)
        REFERENCES public.reservation_cancellations
        (facility_id, reservation_id, request_id, refund_minor, accepted_at),
    CONSTRAINT refund_result_start_fk FOREIGN KEY
        (facility_id, reservation_id, request_id, refund_minor, refund_key, started_at)
        REFERENCES public.cancellation_refund_starts
        (facility_id, reservation_id, request_id, refund_minor, refund_key, started_at),
    -- The optional start reference must never be partially NULL on a success.
    CONSTRAINT cancellation_result_valid CHECK (
        isfinite(resolved_at) AND accepted_at <= resolved_at AND (
            (result = 'not_required' AND refund_minor = 0
                AND refund_key IS NULL AND started_at IS NULL AND refund_id IS NULL)
            OR (result = 'succeeded' AND refund_minor > 0
                AND refund_key IS NOT NULL AND started_at IS NOT NULL AND started_at <= resolved_at
                AND refund_id IS NOT NULL AND refund_id ~ '^re_[a-zA-Z0-9_-]{1,252}$')
        )
    )
);

-- The last complete lookup of a refund after its recorded success. It only spaces the next one.
CREATE TABLE public.cancellation_refund_checks (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    checked_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, reservation_id),
    CONSTRAINT refund_check_result_fk FOREIGN KEY (facility_id, reservation_id)
        REFERENCES public.cancellation_refund_results (facility_id, reservation_id),
    CONSTRAINT refund_check_valid CHECK (isfinite(checked_at))
);

CREATE TABLE public.cancellation_inventory_releases (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    request_id uuid NOT NULL,
    hold_id uuid NOT NULL,
    resolved_at timestamptz NOT NULL,
    released_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, reservation_id),
    CONSTRAINT release_cancellation_fk FOREIGN KEY (facility_id, reservation_id, request_id, hold_id)
        REFERENCES public.reservation_cancellations (facility_id, reservation_id, request_id, hold_id),
    CONSTRAINT release_refund_result_fk FOREIGN KEY (facility_id, reservation_id, request_id, resolved_at)
        REFERENCES public.cancellation_refund_results (facility_id, reservation_id, request_id, resolved_at),
    CONSTRAINT cancellation_release_time_valid CHECK (isfinite(released_at) AND resolved_at <= released_at)
);

-- Confirmation and cancellation logins have different authority. Neither
-- grants access to the other operation, even for the same facility.
CREATE TABLE public.cancellation_request_roles (
    role_oid bigint PRIMARY KEY,
    role_name text NOT NULL UNIQUE,
    facility_id uuid NOT NULL REFERENCES public.facilities (id),
    enabled boolean NOT NULL DEFAULT false,
    CONSTRAINT cancellation_role_oid_valid CHECK (role_oid BETWEEN 1 AND 4294967295),
    CONSTRAINT cancellation_role_name_valid CHECK (octet_length(role_name) BETWEEN 1 AND 63)
);
CREATE INDEX cancellation_roles_facility_idx ON public.cancellation_request_roles (facility_id);

-- Keep the accepted IDs tied to the same positions. The seat and price
-- are copied, since referencing their current values would hide drift.
CREATE UNIQUE INDEX hold_claims_position_id_idx ON public.inventory_hold_claims
    (facility_id, hold_id, quote_id, position, claim_id);
CREATE UNIQUE INDEX reservation_positions_id_idx ON public.reservation_item_positions
    (facility_id, reservation_id, position, item_id);

CREATE TABLE public.cancellation_claim_snapshots (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    request_id uuid NOT NULL,
    hold_id uuid NOT NULL,
    quote_id uuid NOT NULL,
    position integer NOT NULL,
    item_id uuid NOT NULL,
    claim_id uuid NOT NULL,
    product_id uuid NOT NULL,
    product_kind text NOT NULL,
    resource_id uuid NOT NULL,
    resource_capacity integer NOT NULL,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    seat_slots int4range NOT NULL,
    claim_created_at timestamptz NOT NULL,
    people integer NOT NULL,
    tents integer NOT NULL,
    unit_price_minor bigint NOT NULL,
    quantity integer NOT NULL,
    total_minor bigint NOT NULL,
    PRIMARY KEY (facility_id, claim_id),
    CONSTRAINT cancellation_claims_request_fk FOREIGN KEY (facility_id, reservation_id, request_id, hold_id)
        REFERENCES public.reservation_cancellations (facility_id, reservation_id, request_id, hold_id),
    CONSTRAINT cancellation_claims_allocation_fk FOREIGN KEY (facility_id, hold_id, quote_id, position, claim_id)
        REFERENCES public.inventory_hold_claims (facility_id, hold_id, quote_id, position, claim_id),
    CONSTRAINT cancellation_claims_item_fk FOREIGN KEY (facility_id, reservation_id, position, item_id)
        REFERENCES public.reservation_item_positions (facility_id, reservation_id, position, item_id),
    CONSTRAINT cancellation_claims_period_valid CHECK (
        isfinite(claim_created_at) AND isfinite(starts_at) AND isfinite(ends_at) AND starts_at < ends_at
        AND date_trunc('minute', starts_at, 'UTC') = starts_at
        AND date_trunc('minute', ends_at, 'UTC') = ends_at
        AND ends_at - starts_at <= interval '366 days'
    ),
    CONSTRAINT cancellation_claims_line_valid CHECK (
        unit_price_minor >= 0 AND quantity > 0 AND unit_price_minor::numeric * quantity = total_minor
        AND people > 0 AND (
            (product_kind IN ('shared_sauna','private_sauna') AND tents = 0) OR
            (product_kind IN ('day_tent','overnight_tent') AND tents > 0)
        )
    ),
    CONSTRAINT cancellation_claims_seats_valid CHECK (
        resource_capacity > 0 AND NOT isempty(seat_slots) AND (
            (product_kind='shared_sauna' AND NOT lower_inf(seat_slots) AND NOT upper_inf(seat_slots)
             AND lower(seat_slots)>=0 AND upper(seat_slots)<=resource_capacity
             AND upper(seat_slots)::bigint-lower(seat_slots)::bigint=1) OR
            (product_kind IN ('private_sauna','day_tent','overnight_tent') AND lower_inf(seat_slots) AND upper_inf(seat_slots))
        )
    )
);
CREATE INDEX cancellation_claims_request_idx ON public.cancellation_claim_snapshots
    (facility_id, reservation_id, request_id, hold_id);

-- A customer request may not release inventory directly.
CREATE TABLE public.cancellation_release_roles (
    role_oid bigint PRIMARY KEY,
    role_name text NOT NULL UNIQUE,
    facility_id uuid NOT NULL REFERENCES public.facilities (id),
    enabled boolean NOT NULL DEFAULT false,
    CONSTRAINT release_role_oid_valid CHECK (role_oid BETWEEN 1 AND 4294967295),
    CONSTRAINT release_role_name_valid CHECK (octet_length(role_name) BETWEEN 1 AND 63)
);
CREATE INDEX cancellation_release_facility_idx ON public.cancellation_release_roles (facility_id);

-- A provider refund identifies one payment across both refund paths.
-- Late payments already own their present refund ID. A cancellation
-- can observe a pending refund before the success row exists.
CREATE UNIQUE INDEX refund_payment_target_idx ON public.checkout_attempts
    (facility_id, reservation_id, payment_id, paid_at, expires_at);
CREATE UNIQUE INDEX refund_late_result_idx ON public.checkout_attempts
    (facility_id, reservation_id, refund_id);
CREATE UNIQUE INDEX refund_cancellation_request_idx ON public.cancellation_refund_starts
    (facility_id, reservation_id, request_id);

CREATE TABLE public.refund_bindings (
    refund_id text PRIMARY KEY,
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    payment_id text NOT NULL,
    paid_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    late_refund_id text,
    request_id uuid,
    UNIQUE (facility_id, reservation_id),
    UNIQUE (facility_id, reservation_id, refund_id),
    CONSTRAINT refund_bindings_payment_fk FOREIGN KEY (facility_id, reservation_id, payment_id, paid_at, expires_at)
        REFERENCES public.checkout_attempts (facility_id, reservation_id, payment_id, paid_at, expires_at),
    CONSTRAINT refund_bindings_late_fk FOREIGN KEY (facility_id, reservation_id, late_refund_id)
        REFERENCES public.checkout_attempts (facility_id, reservation_id, refund_id),
    CONSTRAINT refund_bindings_request_fk FOREIGN KEY (facility_id, reservation_id, request_id)
        REFERENCES public.cancellation_refund_starts (facility_id, reservation_id, request_id),
    CONSTRAINT refund_bindings_path_valid CHECK (
        (paid_at >= expires_at AND request_id IS NULL AND late_refund_id IS NOT NULL AND late_refund_id = refund_id)
        OR (paid_at < expires_at AND request_id IS NOT NULL AND late_refund_id IS NULL
            AND refund_id ~ '^re_[a-zA-Z0-9_-]{1,252}$')
    )
);

ALTER TABLE public.checkout_attempts ADD CONSTRAINT checkout_refund_binding_fk
    FOREIGN KEY (facility_id, reservation_id, refund_id)
    REFERENCES public.refund_bindings (facility_id, reservation_id, refund_id);
ALTER TABLE public.cancellation_refund_results ADD CONSTRAINT cancellation_refund_binding_fk
    FOREIGN KEY (facility_id, reservation_id, refund_id)
    REFERENCES public.refund_bindings (facility_id, reservation_id, refund_id);

CREATE TABLE public.cancellation_refund_roles (
    role_oid bigint PRIMARY KEY,
    role_name text NOT NULL UNIQUE,
    facility_id uuid NOT NULL REFERENCES public.facilities (id),
    enabled boolean NOT NULL DEFAULT false,
    CONSTRAINT refund_role_oid_valid CHECK (role_oid BETWEEN 1 AND 4294967295),
    CONSTRAINT refund_role_name_valid CHECK (octet_length(role_name) BETWEEN 1 AND 63)
);
CREATE INDEX cancellation_refund_facility_idx ON public.cancellation_refund_roles (facility_id);

-- A legacy start alone cannot attest which Checkout order was verified.
CREATE UNIQUE INDEX refund_checkout_key_idx ON public.checkout_attempts (facility_id, reservation_id, create_key);
CREATE TABLE public.cancellation_refund_targets (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    request_id uuid NOT NULL,
    refund_key uuid NOT NULL,
    started_at timestamptz NOT NULL,
    create_key uuid NOT NULL,
    session_id text NOT NULL,
    payment_id text NOT NULL,
    currency text NOT NULL,
    refund_minor bigint NOT NULL,
    checkout_created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    paid_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, reservation_id),
    UNIQUE (facility_id, reservation_id, request_id, refund_key, started_at),
    CONSTRAINT refund_target_start_fk FOREIGN KEY
        (facility_id, reservation_id, request_id, refund_minor, refund_key, started_at)
        REFERENCES public.cancellation_refund_starts
        (facility_id, reservation_id, request_id, refund_minor, refund_key, started_at),
    CONSTRAINT refund_target_checkout_fk FOREIGN KEY (facility_id, reservation_id, create_key)
        REFERENCES public.checkout_attempts (facility_id, reservation_id, create_key),
    CONSTRAINT refund_target_payment_fk FOREIGN KEY
        (facility_id, reservation_id, session_id, payment_id, currency, refund_minor, checkout_created_at, expires_at, paid_at)
        REFERENCES public.checkout_attempts
        (facility_id, reservation_id, session_id, payment_id, currency, total_minor, created_at, expires_at, paid_at),
    CONSTRAINT refund_target_valid CHECK (create_key <> refund_key AND paid_at < expires_at AND paid_at <= started_at)
);

-- The shared charge row can be written by the ordinary app. Only the
-- protected dispatch record distinguishes an authorized cancellation.
CREATE UNIQUE INDEX refund_charge_link_idx ON public.checkout_refund_evidence (facility_id, reservation_id, charge_digest);
CREATE TABLE public.cancellation_refund_dispatches (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    request_id uuid NOT NULL,
    refund_key uuid NOT NULL,
    started_at timestamptz NOT NULL,
    charge_digest bytea NOT NULL,
    authorized_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, reservation_id),
    CONSTRAINT dispatch_target_fk FOREIGN KEY (facility_id, reservation_id, request_id, refund_key, started_at)
        REFERENCES public.cancellation_refund_targets (facility_id, reservation_id, request_id, refund_key, started_at),
    CONSTRAINT dispatch_charge_fk FOREIGN KEY (facility_id, reservation_id, charge_digest)
        REFERENCES public.checkout_refund_evidence (facility_id, reservation_id, charge_digest),
    CONSTRAINT dispatch_time_valid CHECK (isfinite(authorized_at) AND authorized_at >= started_at)
);

CREATE TABLE public.cancellation_refund_stops (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    request_id uuid NOT NULL,
    refund_key uuid NOT NULL,
    started_at timestamptz NOT NULL,
    reason text NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (facility_id, reservation_id, reason),
    CONSTRAINT refund_stop_target_fk FOREIGN KEY (facility_id, reservation_id, request_id, refund_key, started_at)
        REFERENCES public.cancellation_refund_targets (facility_id, reservation_id, request_id, refund_key, started_at),
    CONSTRAINT refund_stop_valid CHECK (
        reason IN ('other_refund', 'dispute', 'conflict', 'failed') AND isfinite(recorded_at)
    )
);

-- What an owner or manager did about a refund. It keeps the automatic refund
-- from starting and does nothing else. Rows are only added, and the last one counts.
CREATE TABLE public.cancellation_refund_resolutions (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    number integer NOT NULL,
    outcome text NOT NULL,
    -- Everything that was known, possibly nothing. A problem found later is not covered.
    problems text[] NOT NULL,
    recorded_by uuid NOT NULL REFERENCES public.users (id),
    recorded_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, reservation_id, number),
    CONSTRAINT refund_resolution_cancellation_fk FOREIGN KEY (facility_id, reservation_id)
        REFERENCES public.reservation_cancellations (facility_id, reservation_id),
    CONSTRAINT refund_resolution_number_valid CHECK (number >= 1 AND number <= 1000 AND isfinite(recorded_at)),
    CONSTRAINT refund_resolution_outcome_valid CHECK (
        outcome IN ('refunded_in_stripe', 'refunded_otherwise', 'not_needed', 'reopened')
        AND (outcome <> 'reopened' OR number > 1)
    ),
    CONSTRAINT refund_resolution_problems_valid CHECK (
        cardinality(problems) <= 7 AND coalesce(array_ndims(problems), 1) = 1
        AND array_position(problems, NULL) IS NULL
        AND problems <@ ARRAY['conflict', 'delayed', 'dispute', 'duplicate', 'failed', 'other_payment', 'other_refund']
    )
);

-- The facility gives up the seats of a cancellation whose refund was handled
-- by hand. The release login acts on it, because deciding must not write seats.
CREATE TABLE public.cancellation_release_decisions (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    request_id uuid NOT NULL,
    hold_id uuid NOT NULL,
    -- The resolution that the person relied on. Missing when the refund was already settled.
    resolution integer,
    decided_by uuid NOT NULL REFERENCES public.users (id),
    decided_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, reservation_id),
    UNIQUE (facility_id, reservation_id, decided_at),
    CONSTRAINT release_decision_cancellation_fk FOREIGN KEY (facility_id, reservation_id, request_id, hold_id)
        REFERENCES public.reservation_cancellations (facility_id, reservation_id, request_id, hold_id),
    CONSTRAINT release_decision_resolution_fk FOREIGN KEY (facility_id, reservation_id, resolution)
        REFERENCES public.cancellation_refund_resolutions (facility_id, reservation_id, number),
    CONSTRAINT release_decision_time_valid CHECK (isfinite(decided_at))
);

-- Apart from the releases that a verified refund result proves.
CREATE TABLE public.cancellation_decided_releases (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    decided_at timestamptz NOT NULL,
    released_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, reservation_id),
    CONSTRAINT decided_release_decision_fk FOREIGN KEY (facility_id, reservation_id, decided_at)
        REFERENCES public.cancellation_release_decisions (facility_id, reservation_id, decided_at),
    CONSTRAINT decided_release_time_valid CHECK (isfinite(released_at) AND decided_at <= released_at)
);

CREATE UNIQUE INDEX workspace_link_session_idx ON public.auth_sessions (user_id, token_hash, origin);

CREATE TABLE public.workspace_link_intents (
    intent_id uuid PRIMARY KEY,
    user_id uuid NOT NULL,
    session_hash bytea NOT NULL,
    rp_id text NOT NULL,
    origin text NOT NULL,
    challenge bytea NOT NULL UNIQUE,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    UNIQUE (intent_id, user_id, created_at, expires_at),
    CONSTRAINT workspace_link_intent_session_fk FOREIGN KEY (user_id, session_hash, origin)
        REFERENCES public.auth_sessions (user_id, token_hash, origin),
    CONSTRAINT workspace_link_intent_staff CHECK (rp_id = 'localhost' AND origin = 'http://localhost:5174'),
    CONSTRAINT workspace_link_intent_challenge CHECK (octet_length(challenge) = 32),
    CONSTRAINT workspace_link_intent_expiry CHECK (isfinite(created_at) AND isfinite(expires_at)
        AND created_at < expires_at AND expires_at <= created_at + interval '5 minutes')
);

CREATE TABLE public.workspace_link_consumptions (
    intent_id uuid PRIMARY KEY,
    user_id uuid NOT NULL,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    consumed_at timestamptz NOT NULL,
    UNIQUE (intent_id, user_id, consumed_at, expires_at),
    CONSTRAINT workspace_link_consumption_intent_fk FOREIGN KEY (intent_id, user_id, created_at, expires_at)
        REFERENCES public.workspace_link_intents (intent_id, user_id, created_at, expires_at),
    CONSTRAINT workspace_link_consumption_time CHECK (isfinite(consumed_at)
        AND created_at <= consumed_at AND consumed_at < expires_at)
);

CREATE TABLE public.workspace_link_authorizations (
    intent_id uuid PRIMARY KEY,
    user_id uuid NOT NULL,
    consumed_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    credential_id bytea NOT NULL,
    authorized_at timestamptz NOT NULL,
    UNIQUE (intent_id, user_id, authorized_at, expires_at),
    CONSTRAINT workspace_link_authorization_consumption_fk FOREIGN KEY (intent_id, user_id, consumed_at, expires_at)
        REFERENCES public.workspace_link_consumptions (intent_id, user_id, consumed_at, expires_at),
    CONSTRAINT workspace_link_authorization_credential_fk FOREIGN KEY (user_id, credential_id)
        REFERENCES public.passkey_credentials (user_id, id),
    CONSTRAINT workspace_link_authorization_time CHECK (isfinite(authorized_at)
        AND consumed_at <= authorized_at AND authorized_at < expires_at)
);

CREATE TABLE public.workspace_link_handoffs (
    intent_id uuid PRIMARY KEY,
    user_id uuid NOT NULL,
    authorized_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    handed_off_at timestamptz NOT NULL,
    CONSTRAINT workspace_link_handoff_authorization_fk FOREIGN KEY (intent_id, user_id, authorized_at, expires_at)
        REFERENCES public.workspace_link_authorizations (intent_id, user_id, authorized_at, expires_at),
    CONSTRAINT workspace_link_handoff_time CHECK (isfinite(handed_off_at)
        AND authorized_at <= handed_off_at AND handed_off_at < expires_at)
);

-- Only products and users are referenced. A facility key could wait for a hold
-- that already locks the facility and wants this product.
CREATE TABLE public.product_price_changes (
    facility_id uuid NOT NULL,
    product_id uuid NOT NULL,
    revision integer NOT NULL,
    user_id uuid NOT NULL REFERENCES public.users(id),
    currency text NOT NULL,
    previous_minor bigint NOT NULL,
    price_minor bigint NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (facility_id, product_id, revision),
    CONSTRAINT product_price_change_product_fk FOREIGN KEY (facility_id, product_id)
        REFERENCES public.products (facility_id, id),
    CONSTRAINT product_price_change_revision_valid CHECK (revision > 0),
    CONSTRAINT product_price_change_currency_valid CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT product_price_change_amount_valid CHECK (previous_minor >= 0 AND price_minor >= 0
        AND price_minor <= 1000000000 AND price_minor <> previous_minor),
    CONSTRAINT product_price_change_time_valid CHECK (isfinite(recorded_at))
);

-- One revision covers a product's sales rule and opening days, because slots
-- count from the opening time. The time is stored once per change.
CREATE TABLE public.product_schedule_changes (
    facility_id uuid NOT NULL,
    product_id uuid NOT NULL,
    revision integer NOT NULL,
    user_id uuid NOT NULL REFERENCES public.users(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (facility_id, product_id, revision),
    CONSTRAINT product_schedule_change_product_fk FOREIGN KEY (facility_id, product_id)
        REFERENCES public.products (facility_id, id),
    CONSTRAINT product_schedule_change_valid CHECK (revision > 0 AND isfinite(recorded_at))
);

-- A day tent has a rule without times, so its absence needs its own column.
CREATE TABLE public.product_rule_changes (
    facility_id uuid NOT NULL,
    product_id uuid NOT NULL,
    revision integer NOT NULL,
    previously_set boolean NOT NULL,
    previous_slot_minutes integer,
    previous_check_in_minute integer,
    previous_check_out_minute integer,
    slot_minutes integer,
    check_in_minute integer,
    check_out_minute integer,
    PRIMARY KEY (facility_id, product_id, revision),
    CONSTRAINT product_rule_change_fk FOREIGN KEY (facility_id, product_id, revision)
        REFERENCES public.product_schedule_changes (facility_id, product_id, revision),
    CONSTRAINT product_rule_change_previous_valid CHECK (previously_set OR (previous_slot_minutes IS NULL
        AND previous_check_in_minute IS NULL AND previous_check_out_minute IS NULL)),
    CONSTRAINT product_rule_change_differs CHECK (NOT previously_set
        OR previous_slot_minutes IS DISTINCT FROM slot_minutes
        OR previous_check_in_minute IS DISTINCT FROM check_in_minute
        OR previous_check_out_minute IS DISTINCT FROM check_out_minute)
);

-- Missing minutes mean a closed day.
CREATE TABLE public.product_day_changes (
    facility_id uuid NOT NULL,
    product_id uuid NOT NULL,
    revision integer NOT NULL,
    day date NOT NULL,
    previous_opens_minute integer,
    previous_closes_minute integer,
    opens_minute integer,
    closes_minute integer,
    PRIMARY KEY (facility_id, product_id, revision, day),
    CONSTRAINT product_day_change_fk FOREIGN KEY (facility_id, product_id, revision)
        REFERENCES public.product_schedule_changes (facility_id, product_id, revision),
    CONSTRAINT product_day_change_previous_valid CHECK (
        (previous_opens_minute IS NULL AND previous_closes_minute IS NULL)
        OR (previous_opens_minute IS NOT NULL AND previous_closes_minute IS NOT NULL
            AND previous_opens_minute >= 0 AND previous_opens_minute < previous_closes_minute AND previous_closes_minute <= 1440)),
    CONSTRAINT product_day_change_valid CHECK (
        (opens_minute IS NULL AND closes_minute IS NULL)
        OR (opens_minute IS NOT NULL AND closes_minute IS NOT NULL
            AND opens_minute >= 0 AND opens_minute < closes_minute AND closes_minute <= 1440)),
    CONSTRAINT product_day_change_differs CHECK (isfinite(day) AND (previous_opens_minute IS DISTINCT FROM opens_minute
        OR previous_closes_minute IS DISTINCT FROM closes_minute))
);

-- One row holds the whole settings before and after a change of the name, the
-- conditions or the publication. The kind never changes and decides which nights are valid.
CREATE TABLE public.product_settings_changes (
    facility_id uuid NOT NULL,
    product_id uuid NOT NULL,
    revision integer NOT NULL,
    user_id uuid NOT NULL REFERENCES public.users(id),
    kind text NOT NULL,
    previous_name text NOT NULL,
    name text NOT NULL,
    previous_published boolean NOT NULL,
    published boolean NOT NULL,
    previous_capacity integer,
    previous_minimum_duration_minutes integer,
    previous_maximum_duration_minutes integer,
    previous_minimum_nights integer,
    previous_maximum_nights integer,
    capacity integer,
    minimum_duration_minutes integer,
    maximum_duration_minutes integer,
    minimum_nights integer,
    maximum_nights integer,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (facility_id, product_id, revision),
    CONSTRAINT product_settings_change_product_fk FOREIGN KEY (facility_id, product_id, kind)
        REFERENCES public.products (facility_id, id, kind),
    CONSTRAINT product_settings_change_revision_valid CHECK (revision > 0 AND isfinite(recorded_at)),
    CONSTRAINT product_settings_change_name_valid CHECK (
        length(btrim(previous_name)) >= 1 AND length(btrim(previous_name)) <= 200
        AND length(btrim(name)) >= 1 AND length(btrim(name)) <= 200),
    CONSTRAINT product_settings_change_previous_complete CHECK (
        num_nonnulls(previous_capacity, previous_minimum_duration_minutes, previous_maximum_duration_minutes, previous_minimum_nights, previous_maximum_nights) IN (0, 5)),
    CONSTRAINT product_settings_change_conditions_complete CHECK (
        num_nonnulls(capacity, minimum_duration_minutes, maximum_duration_minutes, minimum_nights, maximum_nights) IN (0, 5)
        AND (previous_capacity IS NULL OR capacity IS NOT NULL)),
    CONSTRAINT product_settings_change_conditions_valid CHECK (capacity IS NULL OR (
        capacity > 0 AND minimum_duration_minutes > 0 AND maximum_duration_minutes >= minimum_duration_minutes
        AND ((kind <> 'overnight_tent' AND minimum_nights = 0 AND maximum_nights = 0)
             OR (kind = 'overnight_tent' AND minimum_nights > 0 AND maximum_nights >= minimum_nights)))),
    -- Older data may be marked as published without conditions. No change may create that state.
    CONSTRAINT product_settings_change_published_valid CHECK (
        NOT published OR capacity IS NOT NULL OR previous_published),
    CONSTRAINT product_settings_change_differs CHECK (
        previous_name IS DISTINCT FROM name
        OR previous_published IS DISTINCT FROM published
        OR previous_capacity IS DISTINCT FROM capacity
        OR previous_minimum_duration_minutes IS DISTINCT FROM minimum_duration_minutes
        OR previous_maximum_duration_minutes IS DISTINCT FROM maximum_duration_minutes
        OR previous_minimum_nights IS DISTINCT FROM minimum_nights
        OR previous_maximum_nights IS DISTINCT FROM maximum_nights)
);

-- The name that a facility uses for a person at work. It need not be the legal
-- name. Earlier names are not kept.
CREATE TABLE public.facility_staff_names (
    facility_id uuid NOT NULL,
    user_id uuid NOT NULL,
    name text NOT NULL,
    revision integer NOT NULL DEFAULT 1,
    updated_by uuid NOT NULL REFERENCES public.users(id),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (facility_id, user_id),
    CONSTRAINT facility_staff_name_member_fk FOREIGN KEY (facility_id, user_id)
        REFERENCES public.facility_memberships (facility_id, user_id),
    CONSTRAINT facility_staff_name_valid CHECK (char_length(name) >= 1 AND char_length(name) <= 40 AND name = btrim(name)
        AND name !~ '[[:cntrl:]]'),
    CONSTRAINT facility_staff_name_revision_valid CHECK (revision > 0 AND isfinite(updated_at))
);

-- Work and leave share one table, so that one constraint keeps a person's
-- entries apart. A facility key could wait for a hold that locks the facility.
CREATE TABLE public.staff_shifts (
    facility_id uuid NOT NULL,
    id uuid NOT NULL,
    user_id uuid NOT NULL,
    kind text NOT NULL,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    leave_category text,
    cancelled_at timestamptz,
    PRIMARY KEY (facility_id, id),
    CONSTRAINT staff_shift_member_fk FOREIGN KEY (facility_id, user_id)
        REFERENCES public.facility_memberships (facility_id, user_id),
    CONSTRAINT staff_shift_period_valid CHECK (isfinite(starts_at) AND isfinite(ends_at) AND starts_at < ends_at
        AND (cancelled_at IS NULL OR isfinite(cancelled_at))),
    CONSTRAINT staff_shift_kind_valid CHECK (
        (kind = 'work' AND leave_category IS NULL AND ends_at - starts_at <= '24:00:00'::interval)
        OR (kind = 'leave' AND leave_category IS NOT NULL AND leave_category IN ('paid', 'special', 'absence', 'other')
            AND ends_at - starts_at <= '93 days'::interval)
    ),
    CONSTRAINT staff_shift_minutes_valid CHECK (starts_at = date_trunc('minute', starts_at, 'UTC')
        AND ends_at = date_trunc('minute', ends_at, 'UTC')),
    CONSTRAINT staff_shift_no_overlap EXCLUDE USING gist (
        facility_id extensions.gist_uuid_ops WITH =,
        user_id extensions.gist_uuid_ops WITH =,
        tstzrange(starts_at,ends_at,'[)') WITH &&
    ) WHERE (cancelled_at IS NULL)
);
CREATE INDEX staff_shifts_period_idx ON public.staff_shifts (facility_id, starts_at, id) WHERE cancelled_at IS NULL;

-- Each row is the entry after one change. The preceding revision is the state before it.
CREATE TABLE public.staff_shift_changes (
    facility_id uuid NOT NULL,
    shift_id uuid NOT NULL,
    revision integer NOT NULL,
    request_id uuid,
    user_id uuid NOT NULL REFERENCES public.users(id),
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    leave_category text,
    cancelled boolean NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (facility_id, shift_id, revision),
    CONSTRAINT staff_shift_request_unique UNIQUE (facility_id, request_id),
    CONSTRAINT staff_shift_change_fk FOREIGN KEY (facility_id, shift_id) REFERENCES public.staff_shifts (facility_id, id),
    CONSTRAINT staff_shift_change_valid CHECK (revision > 0 AND (revision = 1) = (request_id IS NOT NULL)
        AND NOT (revision = 1 AND cancelled) AND isfinite(starts_at) AND isfinite(ends_at) AND starts_at < ends_at
        AND isfinite(recorded_at)),
    CONSTRAINT staff_shift_change_category_valid CHECK (leave_category IS NULL
        OR leave_category IN ('paid', 'special', 'absence', 'other'))
);

-- One conversation for each booking, with a summary that keeps the staff list
-- cheap. Only its first message can wait for work that locks the reservation.
CREATE TABLE public.booking_conversations (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    last_number integer NOT NULL DEFAULT 0,
    last_customer_number integer NOT NULL DEFAULT 0,
    handled_number integer NOT NULL DEFAULT 0,
    last_message_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    dismissed_by uuid REFERENCES public.users(id),
    dismissed_at timestamptz,
    PRIMARY KEY (facility_id, reservation_id),
    CONSTRAINT booking_conversation_reservation_fk FOREIGN KEY (facility_id, reservation_id)
        REFERENCES public.reservations (facility_id, id),
    CONSTRAINT booking_conversation_numbers_valid CHECK (last_customer_number >= 0 AND last_customer_number <= last_number
        AND handled_number >= 0 AND handled_number <= last_number),
    CONSTRAINT booking_conversation_times_valid CHECK (isfinite(last_message_at)
        AND (dismissed_by IS NULL) = (dismissed_at IS NULL) AND (dismissed_at IS NULL OR isfinite(dismissed_at)))
);
CREATE INDEX booking_conversations_recent_idx ON public.booking_conversations (facility_id, last_message_at DESC, reservation_id DESC);
CREATE INDEX booking_conversations_waiting_idx ON public.booking_conversations (facility_id, last_message_at DESC, reservation_id DESC)
    WHERE last_customer_number > handled_number;

-- Messages are never changed. The side is stored, because staff can also be customers.
CREATE TABLE public.booking_messages (
    facility_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    number integer NOT NULL,
    request_id uuid NOT NULL,
    sender_id uuid NOT NULL REFERENCES public.users(id),
    from_customer boolean NOT NULL,
    body text NOT NULL,
    sent_at timestamptz NOT NULL,
    PRIMARY KEY (facility_id, reservation_id, number),
    CONSTRAINT booking_message_request_unique UNIQUE (facility_id, reservation_id, request_id),
    CONSTRAINT booking_message_conversation_fk FOREIGN KEY (facility_id, reservation_id)
        REFERENCES public.booking_conversations (facility_id, reservation_id),
    CONSTRAINT booking_message_number_valid CHECK (number > 0 AND isfinite(sent_at)),
    CONSTRAINT booking_message_body_valid CHECK (char_length(body) >= 1 AND char_length(body) <= 1000
        AND body = btrim(body) AND translate(body, chr(10), '') !~ '[[:cntrl:]]')
);
CREATE INDEX booking_messages_customer_idx ON public.booking_messages (facility_id, sender_id, sent_at) WHERE from_customer;
