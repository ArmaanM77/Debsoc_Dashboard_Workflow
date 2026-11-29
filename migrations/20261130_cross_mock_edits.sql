-- Add short references and an explicit owner-scoped score edit; retain all existing rows and IDs.
ALTER TABLE public.dk_cross_debates
 ADD COLUMN IF NOT EXISTS motion_reference text NOT NULL DEFAULT '' CHECK (char_length(motion_reference)<=80);
ALTER TABLE public.dk_cross_participants
 ADD COLUMN IF NOT EXISTS speaker_position integer CHECK (speaker_position IS NULL OR (speaker_position BETWEEN 1 AND 3 AND role='Speaker')),
 ADD COLUMN IF NOT EXISTS score_set_by_member boolean,
 ADD COLUMN IF NOT EXISTS position_set_by_member boolean;

CREATE OR REPLACE FUNCTION public.dk_cross_debates_feed_v2()
RETURNS TABLE(id uuid,debated_on date,opponent text,format text,round_label text,motion text,info_slide text,participants jsonb,motion_reference text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT f.id,f.debated_on,f.opponent,f.format,f.round_label,f.motion,f.info_slide,
   (SELECT jsonb_agg(item.entry || jsonb_build_object('speaker_position',p.speaker_position) ORDER BY item.ord)
    FROM jsonb_array_elements(f.participants) WITH ORDINALITY item(entry,ord)
    JOIN public.dk_cross_participants p ON p.debate_id=f.id AND p.member_key=item.entry->>'member_key'),
   d.motion_reference FROM public.dk_cross_debates_feed() f
 JOIN public.dk_cross_debates d ON d.id=f.id
 ORDER BY d.debated_on DESC,d.created_at DESC
$$;

CREATE OR REPLACE FUNCTION public.dk_cross_check_positions(game uuid) RETURNS void
LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM public.dk_cross_participants p JOIN public.dk_cross_debates d ON d.id=p.debate_id
   WHERE p.debate_id=game AND NOT p.withdrawn AND p.speaker_position>CASE WHEN d.format='AP' THEN 3 ELSE 2 END)
 THEN RAISE EXCEPTION 'BP only has first and second speaker positions'; END IF;
 IF EXISTS(SELECT 1 FROM public.dk_cross_participants p WHERE p.debate_id=game AND NOT p.withdrawn AND p.speaker_position IS NOT NULL
   GROUP BY p.team_slot,p.speaker_position HAVING count(*)>1)
 THEN RAISE EXCEPTION 'Two speakers on the same team cannot have the same position'; END IF;
END $$;

CREATE OR REPLACE FUNCTION public.dk_cross_submit_with_reference(payload jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE reference_text text:=btrim(coalesce(payload->>'motion_reference','')); saved uuid;
BEGIN
 IF char_length(reference_text)>80 THEN RAISE EXCEPTION 'Motion reference must be at most 80 characters'; END IF;
 saved:=public.dk_cross_submit_simple(payload);
 UPDATE public.dk_cross_participants p
 SET speaker_position=(item->>'speaker_position')::integer,position_set_by_member=(p.member_key=public.dk_cross_actor())
 FROM jsonb_array_elements(payload->'participants') item
 WHERE p.debate_id=saved AND p.member_key=item->>'member_key' AND p.role='Speaker' AND NOT p.withdrawn
   AND p.submitted_by=auth.uid() AND p.speaker_position IS NULL AND p.position_set_by_member IS DISTINCT FROM true
   AND item->>'speaker_position' IS NOT NULL;
 PERFORM public.dk_cross_check_positions(saved);
 IF reference_text<>'' THEN
  UPDATE public.dk_cross_debates d SET motion_reference=reference_text
   WHERE d.id=saved AND d.created_by=auth.uid() AND d.motion_reference='';
 END IF;
 RETURN saved;
END $$;

CREATE OR REPLACE FUNCTION public.dk_cross_edit_entry(game uuid, changes jsonb, reference_text text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor text:=public.dk_cross_actor(); item jsonb; target public.dk_cross_participants%ROWTYPE;
  score_value numeric; position_value integer; name_label text; skipped jsonb:='[]'; self_edit boolean;
BEGIN
 IF char_length(btrim(coalesce(reference_text,'')))>80 THEN RAISE EXCEPTION 'Motion reference must be at most 80 characters'; END IF;
 PERFORM 1 FROM public.dk_cross_debates d WHERE d.id=game FOR UPDATE;
 IF NOT EXISTS(SELECT 1 FROM public.dk_cross_participants p WHERE p.debate_id=game AND p.member_key=actor AND NOT p.withdrawn)
 THEN RAISE EXCEPTION 'Only a recorded participant can edit this cross mock'; END IF;
 IF jsonb_typeof(changes) IS DISTINCT FROM 'array' OR jsonb_array_length(changes)>100
 THEN RAISE EXCEPTION 'Invalid participant changes'; END IF;
 FOR item IN SELECT * FROM jsonb_array_elements(changes) LOOP
  SELECT p.* INTO target FROM public.dk_cross_participants p WHERE p.debate_id=game AND p.member_key=item->>'member_key' AND NOT p.withdrawn;
  IF NOT FOUND THEN RAISE EXCEPTION 'The lineup changed; reopen this cross mock'; END IF;
  self_edit:=target.member_key=actor;
  SELECT r.member_name INTO name_label FROM public.dk_cross_roster r WHERE r.member_key=target.member_key;
  IF item ? 'score' THEN
   score_value:=(item->>'score')::numeric;
   IF score_value IS NOT NULL AND (mod(score_value*2,1)<>0 OR
      (target.role='Speaker' AND score_value NOT BETWEEN 60 AND 100) OR
      (target.role='Adjudicator' AND score_value NOT BETWEEN 1 AND 10))
   THEN RAISE EXCEPTION 'Enter a valid score in half-point increments'; END IF;
   IF NOT self_edit AND coalesce(target.score_set_by_member,
      coalesce(target.speaker_score,target.adj_score) IS NOT NULL AND EXISTS(
      SELECT 1 FROM public.dk_profiles profile WHERE profile.user_id=target.submitted_by AND public.dk_cross_key(profile.member_name)=target.member_key))
   THEN skipped:=skipped||jsonb_build_array(name_label||' (score)');
   ELSE UPDATE public.dk_cross_participants SET speaker_score=CASE WHEN target.role='Speaker' THEN score_value END,
      adj_score=CASE WHEN target.role='Adjudicator' THEN score_value END,score_set_by_member=self_edit
     WHERE debate_id=game AND member_key=target.member_key; END IF;
  END IF;
  IF item ? 'speaker_position' THEN
   position_value:=(item->>'speaker_position')::integer;
   IF target.role<>'Speaker' THEN RAISE EXCEPTION 'Only speakers can have a position'; END IF;
   IF NOT self_edit AND target.position_set_by_member IS TRUE
   THEN skipped:=skipped||jsonb_build_array(name_label||' (position)');
   ELSE UPDATE public.dk_cross_participants SET speaker_position=position_value,position_set_by_member=self_edit
     WHERE debate_id=game AND member_key=target.member_key; END IF;
  END IF;
 END LOOP;
 PERFORM public.dk_cross_check_positions(game);
 -- NULL means the editor didn't change the reference; do not overwrite a concurrent edit.
 IF reference_text IS NOT NULL THEN
  UPDATE public.dk_cross_debates d SET motion_reference=btrim(reference_text) WHERE d.id=game;
 END IF;
 RETURN skipped;
END $$;

REVOKE ALL ON FUNCTION public.dk_cross_debates_feed_v2(),public.dk_cross_submit_with_reference(jsonb),public.dk_cross_edit_entry(uuid,jsonb,text),public.dk_cross_check_positions(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.dk_cross_debates_feed_v2() TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.dk_cross_submit_with_reference(jsonb),public.dk_cross_edit_entry(uuid,jsonb,text) TO authenticated;
NOTIFY pgrst,'reload schema';
