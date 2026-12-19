-- The shared fixture also feeds a Swift worker. Keep the additional
-- customers and these synthetic changes on the socket-only replay.
DO $fixture$
DECLARE
    site constant uuid := '02000000-0000-4000-8000-000000000001';
    booking constant uuid := '02000001-0000-4000-8000-000000000029';
    original record;
    second_room uuid := gen_random_uuid();
    private_visit uuid := gen_random_uuid();
    stay uuid := gen_random_uuid();
    tent uuid := gen_random_uuid();
    item uuid;
    claim uuid;
    line record;
BEGIN
    IF session_user<>'sauna_admin' OR current_user<>session_user OR current_database()<>'sauna_atlas_replay'
       OR inet_client_addr() IS NOT NULL OR current_setting('listen_addresses')<>''
       OR EXISTS (SELECT FROM pg_roles WHERE rolname=current_user AND
                  (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)) THEN
        RAISE EXCEPTION 'Unexpected allocation replay context';
    END IF;

    SELECT h.id,h.quote_id,h.created_at,c.product_id,c.resource_id,c.ends_at INTO STRICT original
    FROM public.reservation_holds r JOIN public.inventory_holds h ON h.facility_id=r.facility_id AND h.id=r.hold_id
    JOIN public.inventory_hold_claims hc ON hc.facility_id=h.facility_id AND hc.hold_id=h.id
    JOIN public.inventory_claims c ON c.facility_id=hc.facility_id AND c.id=hc.claim_id
    WHERE r.facility_id=site AND r.reservation_id=booking AND hc.position=0;

    INSERT INTO public.products(facility_id,id,kind,name,currency,unit_price_minor) VALUES
        (site,private_visit,'private_sauna','Synthetic exclusive','JPY',0),
        (site,stay,'overnight_tent','Synthetic tent','JPY',200);
    INSERT INTO public.product_offerings VALUES
        (site,private_visit,'private_sauna',2,60,180,0,0),
        (site,stay,'overnight_tent',2,60,3000,1,3);
    INSERT INTO public.inventory_resources VALUES
        (site,second_room,'sauna','Second room',2,true), (site,tent,'tent','Tent',2,true);
    INSERT INTO public.inventory_product_resources VALUES
        (site,original.product_id,'shared_sauna',second_room,'sauna'),
        (site,private_visit,'private_sauna',original.resource_id,'sauna'),
        (site,stay,'overnight_tent',tent,'tent');

    UPDATE public.cart_quote_items SET people=2,units=2,
        unit_price_minor=CASE position WHEN 0 THEN 300 ELSE 0 END,
        total_minor=CASE position WHEN 0 THEN 600 ELSE 0 END
    WHERE facility_id=site AND quote_id=original.quote_id;
    UPDATE public.reservation_items i SET quantity=2,unit_price_minor=q.unit_price_minor
    FROM public.cart_quote_items q JOIN public.reservation_item_positions p
      ON p.facility_id=q.facility_id AND p.position=q.position
    WHERE i.facility_id=site AND i.reservation_id=booking AND p.facility_id=site AND p.reservation_id=booking
      AND p.item_id=i.id AND q.quote_id=original.quote_id;
    FOR line IN SELECT * FROM public.cart_quote_items WHERE facility_id=site AND quote_id=original.quote_id LOOP
        claim := gen_random_uuid();
        INSERT INTO public.inventory_claims VALUES (site,claim,line.product_id,line.kind,second_room,2,
            line.starts_at,line.ends_at,int4range(1,2),original.created_at,NULL);
        INSERT INTO public.inventory_hold_claims VALUES (site,original.id,original.quote_id,line.position,claim);
    END LOOP;

    -- One tent for two nights consumes one claim and bills two units.
    INSERT INTO public.cart_quote_items VALUES
        (site,original.quote_id,2,private_visit,'private_sauna',
         original.ends_at,original.ends_at+interval '1 hour',2,0,0,1,0),
        (site,original.quote_id,3,stay,'overnight_tent',
         original.ends_at+interval '1 hour',original.ends_at+interval '49 hours',2,1,200,2,400);
    FOR line IN SELECT * FROM public.cart_quote_items
                WHERE facility_id=site AND quote_id=original.quote_id AND position>=2 LOOP
        item := gen_random_uuid();
        claim := gen_random_uuid();
        INSERT INTO public.reservation_items(facility_id,id,reservation_id,product_id,product_name_snapshot,
                                             quantity,unit_price_minor,starts_at,ends_at)
            VALUES (site,item,booking,line.product_id,'Allocation replay',line.units,line.unit_price_minor,
                    line.starts_at,line.ends_at);
        INSERT INTO public.reservation_item_positions VALUES (site,booking,item,line.position);
        INSERT INTO public.inventory_claims VALUES
            (site,claim,line.product_id,line.kind,CASE WHEN line.position=2 THEN original.resource_id ELSE tent END,2,
             line.starts_at,line.ends_at,int4range(NULL,NULL),original.created_at,NULL);
        INSERT INTO public.inventory_hold_claims VALUES (site,original.id,original.quote_id,line.position,claim);
    END LOOP;
END;
$fixture$;
