-- Correct a saved room by ID without deleting its debate or changing its date/format.
ALTER TABLE public.dk_cross_participants ADD COLUMN IF NOT EXISTS removed_by_lineup_edit boolean NOT NULL DEFAULT false;
CREATE OR REPLACE FUNCTION public.dk_cross_edit_room(game uuid, changes jsonb, reference_text text,
 motion_text text, lineup jsonb, expected_lineup jsonb, expected_motion text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor text:=public.dk_cross_actor(); debate public.dk_cross_debates%ROWTYPE;
 old public.dk_cross_participants%ROWTYPE; item jsonb; current_lineup jsonb;
 key text; new_role text; slot integer; team_cap integer; speaker_cap integer;
BEGIN
 SELECT d.* INTO debate FROM public.dk_cross_debates d WHERE d.id=game;
 IF NOT FOUND THEN RAISE EXCEPTION 'Cross mock not found'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(jsonb_build_array(debate.debated_on::text,debate.format)::text,0));
 SELECT d.* INTO debate FROM public.dk_cross_debates d WHERE d.id=game FOR UPDATE;
 IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM public.dk_cross_participants p WHERE p.debate_id=game AND p.member_key=actor AND NOT p.withdrawn)
 THEN RAISE EXCEPTION 'Only a recorded participant can edit this cross mock'; END IF;
 IF lineup IS NOT NULL THEN
  IF jsonb_typeof(lineup) IS DISTINCT FROM 'array' OR jsonb_array_length(lineup) NOT BETWEEN 1 AND 100
  THEN RAISE EXCEPTION 'Enter a valid participant list'; END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_array(p.member_key,p.role,p.team_slot) ORDER BY p.member_key COLLATE "C"),'[]')
  INTO current_lineup FROM public.dk_cross_participants p WHERE p.debate_id=game AND NOT p.withdrawn;
  IF expected_lineup IS NULL OR NOT (current_lineup @> expected_lineup AND expected_lineup @> current_lineup)
  THEN RAISE EXCEPTION 'The lineup changed. Close and reopen the editor before saving'; END IF;
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(lineup) r WHERE r->>'member_key'=actor)
  THEN RAISE EXCEPTION 'Keep yourself in the lineup or use Remove my participation'; END IF;
  IF jsonb_array_length(lineup)<>(SELECT count(DISTINCT r->>'member_key') FROM jsonb_array_elements(lineup) r)
  THEN RAISE EXCEPTION 'Each member can appear only once'; END IF;
  team_cap:=CASE WHEN debate.format='AP' THEN 2 ELSE 3 END;
  speaker_cap:=CASE WHEN debate.format='AP' THEN 3 ELSE 2 END;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(lineup) r WHERE r->>'role'='Speaker'
    GROUP BY r->>'team_slot' HAVING count(*)>speaker_cap)
  THEN RAISE EXCEPTION 'Too many speakers on one team'; END IF;
  -- A member's own participation takes precedence over a conflicting correction.
  IF EXISTS(SELECT 1 FROM public.dk_cross_participants p WHERE p.debate_id=game AND p.member_key<>actor AND NOT p.withdrawn
    AND (p.confirmed OR p.score_set_by_member IS TRUE OR p.position_set_by_member IS TRUE)
    AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(lineup) r WHERE r->>'member_key'=p.member_key
      AND r->>'role'=p.role AND (r->>'team_slot')::integer IS NOT DISTINCT FROM p.team_slot))
  THEN RAISE EXCEPTION 'A member entered their own participation. They must change their role or team'; END IF;
  UPDATE public.dk_cross_participants p SET withdrawn=true,removed_by_lineup_edit=true
   WHERE p.debate_id=game AND NOT p.withdrawn AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(lineup) r WHERE r->>'member_key'=p.member_key);
  FOR item IN SELECT * FROM jsonb_array_elements(lineup) LOOP
   key:=item->>'member_key'; new_role:=item->>'role'; slot:=(item->>'team_slot')::integer;
   IF new_role IS NULL OR new_role NOT IN ('Speaker','Adjudicator') OR
      (new_role='Speaker' AND (slot IS NULL OR slot NOT BETWEEN 1 AND team_cap)) OR
      (new_role='Adjudicator' AND slot IS NOT NULL)
   THEN RAISE EXCEPTION 'Select a valid role and team'; END IF;
   SELECT p.* INTO old FROM public.dk_cross_participants p WHERE p.debate_id=game AND p.member_key=key;
   IF FOUND AND NOT old.withdrawn AND old.role=new_role AND old.team_slot IS NOT DISTINCT FROM slot THEN CONTINUE; END IF;
   IF FOUND AND old.withdrawn AND NOT old.removed_by_lineup_edit AND key<>actor
   THEN RAISE EXCEPTION 'A member who withdrew cannot be re-added by another account'; END IF;
   IF NOT FOUND THEN
    IF NOT EXISTS(SELECT 1 FROM public.dk_cross_roster r WHERE r.member_key=key AND r.active)
    THEN RAISE EXCEPTION 'Select a registered member'; END IF;
    INSERT INTO public.dk_cross_participants(debate_id,member_key,role,team_slot,submitted_by,confirmed)
    VALUES(game,key,new_role,slot,auth.uid(),key=actor);
   ELSE
    UPDATE public.dk_cross_participants p SET role=new_role,team_slot=slot,withdrawn=false,removed_by_lineup_edit=false,
      confirmed=p.confirmed OR key=actor,
      speaker_score=CASE WHEN new_role=p.role THEN p.speaker_score END,
      adj_score=CASE WHEN new_role=p.role THEN p.adj_score END,
      score_set_by_member=CASE WHEN new_role=p.role THEN p.score_set_by_member END,
      speaker_position=CASE WHEN new_role=p.role AND slot IS NOT DISTINCT FROM p.team_slot THEN p.speaker_position END,
      position_set_by_member=CASE WHEN new_role=p.role AND slot IS NOT DISTINCT FROM p.team_slot THEN p.position_set_by_member END
     WHERE p.debate_id=game AND p.member_key=key;
   END IF;
  END LOOP;
 END IF;
 IF motion_text IS NOT NULL THEN
  IF debate.motion IS DISTINCT FROM expected_motion THEN RAISE EXCEPTION 'The motion changed. Close and reopen the editor before saving'; END IF;
  IF char_length(btrim(motion_text)) NOT BETWEEN 1 AND 2000 THEN RAISE EXCEPTION 'Enter the full motion'; END IF;
  UPDATE public.dk_cross_debates d SET motion=btrim(motion_text),
    fingerprint=encode(sha256(convert_to(jsonb_build_array(d.debated_on::text,d.format,public.dk_cross_key(d.opponent),
     public.dk_cross_key(d.round_label),public.dk_cross_key(btrim(motion_text)))::text,'UTF8')),'hex')
   WHERE d.id=game;
 END IF;
 RETURN public.dk_cross_edit_entry(game,changes,reference_text);
EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION 'A cross mock with these details already exists; nothing was changed';
END $$;
REVOKE ALL ON FUNCTION public.dk_cross_edit_room(uuid,jsonb,text,text,jsonb,jsonb,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.dk_cross_edit_room(uuid,jsonb,text,text,jsonb,jsonb,text) TO authenticated;
NOTIFY pgrst,'reload schema';
