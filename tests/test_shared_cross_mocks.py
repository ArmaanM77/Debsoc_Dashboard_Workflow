"""Shared-debate integration checks. Only a disposable, network-isolated DB is used."""
import json
import subprocess
from test_account_link_database import AccountLinkDatabaseTest as Database


class SharedCrossMocksTest(Database):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.sql('ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon,authenticated;')
        cls.sql((__import__('pathlib').Path(__file__).resolve().parents[1] / 'migrations/20261027_shared_cross_mocks.sql').read_text())
        cls.sql((__import__('pathlib').Path(__file__).resolve().parents[1] / 'migrations/20261027_simple_cross_mock_submission.sql').read_text())
        cls.sql((__import__('pathlib').Path(__file__).resolve().parents[1] / 'migrations/20261027_cross_mock_matching.sql').read_text())
        cls.sql((__import__('pathlib').Path(__file__).resolve().parents[1] / 'migrations/20261130_cross_mock_edits.sql').read_text())
        cls.sql((__import__('pathlib').Path(__file__).resolve().parents[1] / 'migrations/20261201_cross_mock_room_corrections.sql').read_text())
        cls.sql((__import__('pathlib').Path(__file__).resolve().parents[1] / 'migrations/20261217_cross_mock_replies_and_feedback.sql').read_text())
        cls.sql("INSERT INTO public.dk_cross_roster(member_key,member_name,year) SELECT lower(n),n,'1' FROM unnest(ARRAY['Alice','Bob','Carol','Dave','Eve','Frank','Grace','Hana','Ivan']) n")

    def setUp(self):
        super().setUp()
        self.sql('TRUNCATE public.dk_cross_participants,public.dk_cross_debates;')
        if self._testMethodName in SharedCrossMocksTest.__dict__:
            for number, name in enumerate(['Alice','Bob','Carol','Dave','Eve'],1):
                self.sql(self.claim(number,name))

    def entry(self, **overrides):
        result=dict(debated_on='2026-10-20',opponent='Other society',format='AP',round_label='R1 A',motion='This House would test its code.',info_slide='Some context.',participants=[self.speaker('alice'),self.speaker('bob')])
        result.update(overrides)
        return result

    @staticmethod
    def speaker(name, team=1, score=None):
        return dict(member_key=name,role='Speaker',team_slot=team,speaker_score=score,adj_score=None)

    def query(self, number, entry):
        value=json.dumps(entry).replace("'","''")
        return self.as_user(number,f"SELECT public.dk_cross_submit('{value}'::jsonb);")

    def save(self, number=1, entry=None, success=True):
        result=self.sql(self.query(number,entry or self.entry()),success=success)
        return result.stdout.strip().splitlines()[-1] if success else result

    def scalar(self, sql):
        return self.sql(sql).stdout.strip()

    def test_shared_editor_supports_nonparticipants_and_keeps_reply_out_of_attendance(self):
        entry=self.entry(participants=[dict(self.speaker('alice',score=75),speaker_position=1),
            dict(self.speaker('alice',score=77),speaker_position=2),
            dict(self.speaker('alice',score=38.5),speech_kind='reply'),
            dict(member_key='bob',role='Adjudicator',adj_score=8,adj_feedback='Clear comparisons')])
        def save(actor, item, success=True):
            data=json.dumps(item).replace("'","''")
            return self.sql(self.as_user(actor,f"SELECT public.dk_cross_save_room_v3('{data}'::jsonb);"),success=success)
        game=save(4,entry).stdout.strip().splitlines()[-1]
        self.assertEqual(self.scalar(f"SELECT count(*) FROM public.dk_cross_participants WHERE debate_id='{game}' AND NOT withdrawn"),'2')
        self.assertEqual(self.scalar(f"SELECT extra_speeches->1->>'speaker_score' FROM public.dk_cross_debates_feed_v3() WHERE id='{game}'"),'38.5')
        self.assertEqual(self.scalar(f"SELECT e->>'adj_feedback' FROM public.dk_cross_debates_feed_v3(), jsonb_array_elements(participants) e WHERE id='{game}' AND e->>'role'='Adjudicator'"),'Clear comparisons')
        revision=self.scalar(f"SELECT revision FROM public.dk_cross_debates_feed_v3() WHERE id='{game}'")
        self.assertEqual(self.scalar(f"SELECT (created_at IS NOT NULL)::text FROM public.dk_cross_debates_feed_v3() WHERE id='{game}'"),'true')
        change=dict(entry,game=game,revision=revision,motion='Corrected motion')
        save(5,change)
        self.assertIn('changed',save(4,change,False).stderr)
        self.assertIn('already exists',save(5,dict(entry,motion='Corrected motion'),False).stderr)
        self.assertEqual(self.scalar(f"SELECT motion FROM public.dk_cross_debates WHERE id='{game}'"),'Corrected motion')
        self.assertIn('same team',save(4,dict(entry,motion='Invalid reply',participants=[dict(self.speaker('alice',score=39),speech_kind='reply')]),False).stderr)
        self.sql("SET ROLE anon; SELECT public.dk_cross_save_room_v3('{}');",success=False)
        self.sql("SET ROLE anon; SELECT count(*) FROM public.dk_cross_debates_feed_v3();")

    def simple(self, number=1, entry=None, success=True):
        data=dict(entry or self.entry());data.pop('round_label',None)
        command=self.query(number,data).replace('dk_cross_submit(', 'dk_cross_submit_simple(')
        result=self.sql(command,success=success)
        return result.stdout.strip().splitlines()[-1] if success else result

    def test_room_correction_preserves_id_and_protects_self_reported_participation(self):
        game=self.simple()
        motion='This House would test its code.'
        expected=[['alice','Speaker',1],['bob','Speaker',1]]
        next_lineup=[self.speaker('alice'),self.speaker('carol'),dict(member_key='bob',role='Adjudicator',team_slot=None)]
        def correct(user,lineup,seen,success=True):
            return self.sql(self.as_user(user,f"SELECT public.dk_cross_edit_room('{game}','[]',NULL,'Corrected motion','{json.dumps(lineup)}','{json.dumps(seen)}','{motion}');"),success=success)
        correct(4,next_lineup,expected,False)
        correct(1,next_lineup,expected[:1],False)
        correct(1,next_lineup,expected)
        self.assertEqual(self.scalar(f"SELECT motion FROM public.dk_cross_debates WHERE id='{game}'"),'Corrected motion')
        self.assertEqual(self.scalar(f"SELECT string_agg(member_key||':'||role,',' ORDER BY member_key) FROM public.dk_cross_participants WHERE debate_id='{game}' AND NOT withdrawn"),'alice:Speaker,bob:Adjudicator,carol:Speaker')
        self.sql(self.as_user(2,f"SELECT public.dk_cross_edit_entry('{game}','[{{\"member_key\":\"bob\",\"score\":8}}]',NULL);"))
        new_expected=[['alice','Speaker',1],['bob','Adjudicator',None],['carol','Speaker',1]]
        result=correct(1,[self.speaker('alice'),self.speaker('carol')],new_expected,False)
        self.assertIn('member entered their own participation',result.stderr)
        self.assertEqual(self.scalar("SELECT count(*) FROM public.dk_cross_debates"),'1')

    def test_edit_by_id_updates_room_but_prioritizes_members_own_fields(self):
        first=self.simple(entry=self.entry(participants=[self.speaker('alice',score=72),self.speaker('bob',score=74)]))
        second=self.simple(entry=self.entry(motion='This House would invest in trains.'))
        def edit(user,changes,reference="NULL",success=True):
            payload=json.dumps(changes)
            return self.sql(self.as_user(user,f"SELECT public.dk_cross_edit_entry('{first}','{payload}',{reference});"),success=success)
        edit(1,[{'member_key':'alice','score':78.5,'speaker_position':1},{'member_key':'bob','score':75,'speaker_position':2}],"'  Code testing  '")
        edit(2,[{'member_key':'bob','score':79,'speaker_position':3}])
        skipped=edit(1,[{'member_key':'bob','score':81,'speaker_position':2}]).stdout
        self.assertIn('Bob (score)',skipped)
        self.assertIn('Bob (position)',skipped)
        edit(3,[{'member_key':'alice','score':82}],"'No'",success=False)
        edit(1,[{'member_key':'alice','score':120}],success=False)
        edit(1,[{'member_key':'alice','speaker_position':3}],success=False)
        self.assertEqual(self.scalar("SELECT count(*) FROM public.dk_cross_debates"),'2')
        self.assertEqual(self.scalar(f"SELECT motion_reference || ':' || motion FROM public.dk_cross_debates_feed_v2() WHERE id='{first}'"),'Code testing:This House would test its code.')
        self.assertEqual(self.scalar(f"SELECT motion FROM public.dk_cross_debates WHERE id='{second}'"),'This House would invest in trains.')
        self.assertEqual(self.scalar(f"SELECT string_agg(speaker_score::text||':'||speaker_position,',' ORDER BY member_key) FROM public.dk_cross_participants WHERE debate_id='{first}'"),'78.5:1,79:3')

    def test_new_submission_accepts_reference_and_lists_it_in_public_feed(self):
        entry=self.entry(motion_reference='Coding',participants=[dict(self.speaker('alice'),speaker_position=3)])
        command=self.query(1,entry).replace('dk_cross_submit(', 'dk_cross_submit_with_reference(')
        game=self.scalar(command).splitlines()[-1]
        self.assertEqual(self.scalar(f"SELECT motion_reference FROM public.dk_cross_debates_feed_v2() WHERE id='{game}'"),'Coding')
        self.assertEqual(self.scalar(f"SELECT participants->0->>'speaker_position' FROM public.dk_cross_debates_feed_v2() WHERE id='{game}'"),'3')
        invalid=dict(entry,format='BP')
        self.sql(self.query(1,invalid).replace('dk_cross_submit(', 'dk_cross_submit_with_reference('),success=False)

    def test_simple_form_merges_without_round_or_debate_selector(self):
        game=self.simple()
        self.assertEqual(game,self.simple(2))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'1')
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants WHERE confirmed'),'2')

    def test_separate_accounts_can_each_add_a_different_complete_team_as_local_team_one(self):
        first=self.entry(participants=[self.speaker(n) for n in ['alice','bob','carol']])
        second=self.entry(participants=[self.speaker(n) for n in ['dave','eve','frank']])
        game=self.simple(1,first);self.assertEqual(game,self.simple(4,second))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'1')
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants'),'6')
        self.assertEqual(self.scalar("SELECT count(*) FROM public.dk_cross_participants WHERE team_slot=2"),'3')
        self.assertEqual(game,self.simple(5,second));self.assertEqual(game,self.simple(2,first))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants WHERE confirmed'),'4')

    def test_reversed_team_order_and_individual_team_member_do_not_duplicate(self):
        first=self.entry(participants=[self.speaker('alice'),self.speaker('bob'),self.speaker('carol',2),self.speaker('dave',2)])
        reverse=self.entry(participants=[self.speaker('carol'),self.speaker('dave'),self.speaker('alice',2),self.speaker('bob',2)])
        game=self.simple(1,first);self.assertEqual(game,self.simple(3,reverse))
        self.assertEqual(game,self.simple(4,self.entry(participants=[self.speaker('dave')])))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants'),'4')
        self.assertEqual(self.scalar("SELECT team_slot FROM public.dk_cross_participants WHERE member_key='dave'"),'2')

    def test_against_optional_missing_later_filled_without_losing_record(self):
        game=self.simple(entry=self.entry(opponent=''))
        self.assertEqual(self.scalar('SELECT opponent FROM public.dk_cross_debates'),'')
        self.assertEqual(game,self.simple(2,self.entry(opponent='IIT Delhi')))
        self.assertEqual(self.scalar('SELECT opponent FROM public.dk_cross_debates'),'IIT Delhi')
        self.assertEqual(game,self.simple(entry=self.entry(opponent=None)))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'1')

    def test_motion_spelling_abbreviations_and_university_lists_match_without_rewriting_motion(self):
        motion='This House would prioritise accessible education over competitive examinations for university admissions.'
        game=self.simple(entry=self.entry(motion=motion,opponent='IIT Delhi, IIT Bombay'))
        variant='THW prioritise accessible educatoin over competitive examinations for university admissions!'
        self.assertEqual(game,self.simple(2,self.entry(motion=variant,opponent='IITB & Indian Institute of Technology Delhi')))
        self.assertEqual(self.scalar('SELECT motion FROM public.dk_cross_debates'),motion)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants'),'2')

    def test_different_days_formats_known_opponents_negation_and_numbers_remain_distinct(self):
        motion='This House would allocate 20 percent of public spending to higher education.'
        self.simple(entry=self.entry(motion=motion,opponent='IIT Delhi'))
        for data in [self.entry(motion=motion,opponent='IIT Bombay'),self.entry(motion=motion,opponent='IIT Delhi',debated_on='2026-10-19'),self.entry(motion=motion,opponent='IIT Delhi',format='BP'),self.entry(motion=motion.replace('would allocate','would not allocate'),opponent='IIT Delhi'),self.entry(motion=motion.replace('20 percent','30 percent'),opponent='IIT Delhi')]:
            self.simple(entry=data)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'6')

    def test_missing_opponent_does_not_guess_between_existing_named_debates(self):
        self.simple(entry=self.entry(opponent='IIT Delhi'))
        self.simple(entry=self.entry(opponent='IIT Bombay'))
        self.simple(2,self.entry(opponent=''),success=False)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'2')

    def test_distinct_short_university_codes_are_not_fuzzy_typo_matches(self):
        first=self.simple(entry=self.entry(opponent='IITD'))
        second=self.simple(entry=self.entry(opponent='IITB'))
        self.assertNotEqual(first,second)
        self.assertEqual(first,self.simple(2,self.entry(opponent='Indian Institute of Technology Delhi')))
        self.assertEqual(second,self.simple(2,self.entry(opponent='IIT Bombay')))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'2')

    def test_shared_initials_do_not_conflate_distinct_university_campuses(self):
        for left,right in [('IITB','IIT BHU'),('IITD','IIT Dharwad'),('IIT Bombay','IIT Bhubaneswar'),('Delhi University','Dibrugarh University')]:
            score=self.scalar("SELECT coalesce(public.dk_cross_uni_match('%s','%s'),0)" % (left,right))
            self.assertEqual(float(score),0,(left,right,score))
        self.assertEqual(self.scalar("SELECT public.dk_cross_uni_match('IITBHU','Indian Institute of Technology BHU')"),'1')

    def test_partial_groups_without_overlap_are_not_guessed_into_existing_teams(self):
        game=self.simple(entry=self.entry(participants=[self.speaker('alice')]))
        self.simple(2,self.entry(participants=[self.speaker('bob')]),success=False)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants'),'1')
        self.assertEqual(game,self.simple(2,self.entry(participants=[self.speaker('alice'),self.speaker('bob')])))
        self.assertEqual(game,self.simple(3,self.entry(participants=[self.speaker('carol',2)])))
        self.assertEqual(self.scalar("SELECT team_slot FROM public.dk_cross_participants WHERE member_key='bob'"),'1')
        self.assertEqual(self.scalar("SELECT team_slot FROM public.dk_cross_participants WHERE member_key='carol'"),'2')

    def test_many_motion_edits_require_review_instead_of_creating_a_duplicate(self):
        motion='This House would prioritise accessible education over competitive examinations for university admissions.'
        self.simple(entry=self.entry(motion=motion))
        variant=motion.replace('education','educatoin').replace('competitive','competitve').replace('examinations','examiantions')
        self.simple(2,self.entry(motion=variant),success=False)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'1')

    def test_bp_three_distinct_accounts_and_local_team_ones_keep_two_speaker_cap(self):
        game=self.simple(1,self.entry(format='BP',participants=[self.speaker('alice'),self.speaker('bob')]))
        self.assertEqual(game,self.simple(3,self.entry(format='BP',participants=[self.speaker('carol'),self.speaker('dave')])))
        self.assertEqual(game,self.simple(5,self.entry(format='BP',participants=[self.speaker('eve'),self.speaker('frank')])))
        self.assertEqual(self.scalar('SELECT count(DISTINCT team_slot) FROM public.dk_cross_participants'),'3')
        self.simple(2,self.entry(format='BP',participants=[self.speaker('bob'),self.speaker('grace')]),success=False)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants'),'6')

    def test_concurrent_separate_teams_with_fuzzy_metadata_share_one_debate(self):
        motion='This House would prioritise accessible education over competitive examinations for university admissions.'
        entries=[self.entry(motion=motion,opponent='IIT Delhi',participants=[self.speaker(n) for n in ['alice','bob','carol']]),
                 self.entry(motion=motion.replace('education','educatoin'),opponent='IITD',participants=[self.speaker(n) for n in ['dave','eve','frank']])]
        commands=[self.query(number,entry).replace('dk_cross_submit(', 'dk_cross_submit_simple(') for number,entry in zip([1,4],entries)]
        processes=[subprocess.Popen(self.command(),stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True) for _ in commands]
        for process,command in zip(processes,commands):
            process.stdin.write('BEGIN; '+command+' SELECT pg_sleep(.3); COMMIT;');process.stdin.close()
        outcomes=[p.wait(timeout=20) for p in processes];errors=[]
        for p in processes:errors.append(p.stderr.read());p.stdout.close();p.stderr.close()
        self.assertEqual(outcomes,[0,0],errors)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'1')
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants'),'6')

    def test_matching_helpers_stay_private_even_with_supabase_default_grants(self):
        for function in ["dk_cross_match_text('THW test')","dk_cross_word_close('education','educatoin')","dk_cross_motion_match('a','b')","dk_cross_uni_text('IIT Delhi')","dk_cross_uni_key('IITD')","dk_cross_uni_match('IITD','IIT Delhi')"]:
            self.sql(f'SET ROLE anon; SELECT public.{function}',success=False)
            self.sql(self.as_user(1,f'SELECT public.{function}'),success=False)

    def test_simple_form_reuses_legacy_record_without_rewriting_its_room(self):
        game=self.save(entry=self.entry(round_label='Original room'))
        self.assertEqual(game,self.simple(2))
        self.assertEqual(self.scalar('SELECT round_label FROM public.dk_cross_debates'),'Original room')

    def test_simple_form_recognises_existing_team_for_individual_teammate_submission(self):
        game=self.save(entry=self.entry(participants=[self.speaker('alice',2),self.speaker('bob',2)]))
        self.assertEqual(game,self.simple(2,self.entry(participants=[self.speaker('bob')])) )
        self.assertEqual(self.scalar("SELECT team_slot FROM public.dk_cross_participants WHERE member_key='bob'"),'2')

    def test_ambiguous_legacy_rounds_are_never_silently_combined(self):
        self.save();self.save(entry=self.entry(round_label='R2 A'))
        self.simple(2,success=False)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'2')

    def test_simple_submission_keeps_identity_privacy_motion_and_cap_checks(self):
        self.simple(entry=self.entry(motion=''),success=False)
        self.simple(entry=self.entry(participants=[self.speaker(n) for n in ['alice','bob','carol','dave']]),success=False)
        self.sql("SET ROLE anon; SELECT public.dk_cross_submit_simple('{}')",success=False)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'0')

    def test_shared_team_submissions_are_idempotent_and_self_confirmed(self):
        game=self.save()
        self.assertEqual(game,self.save())
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'1')
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants'),'2')
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants WHERE confirmed'),'1')
        self.assertEqual(game,self.save(2))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants WHERE confirmed'),'2')
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants WHERE speaker_score IS NULL'),'2')

    def test_individual_entries_and_two_teams_merge_without_losing_people(self):
        game=self.save(entry=self.entry(participants=[self.speaker('alice')]))
        self.assertEqual(game,self.save(2,self.entry(participants=[self.speaker('bob'),self.speaker('carol',2)])))
        self.assertEqual(game,self.save(3,self.entry(participants=[self.speaker('carol',2),self.speaker('dave',2)])))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants'),'4')
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants WHERE confirmed'),'3')

    def test_caps_ap_two_teams_of_three_bp_three_of_two(self):
        self.save(entry=self.entry(participants=[self.speaker(n) for n in ['alice','bob','carol']]))
        self.save(entry=self.entry(participants=[self.speaker('alice'),self.speaker('dave')]),success=False)
        self.save(entry=self.entry(participants=[self.speaker('alice'),self.speaker('eve',3)]),success=False)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants'),'3')
        self.save(entry=self.entry(format='BP',participants=[self.speaker('alice'),self.speaker('bob'),self.speaker('carol',2),self.speaker('dave',2),self.speaker('eve',3)]))
        self.save(entry=self.entry(format='BP',participants=[self.speaker('alice'),self.speaker('frank')]),success=False)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'2')

    def test_all_roles_optional_scores_and_strict_ranges(self):
        adj=dict(member_key='alice',role='Adjudicator',team_slot=None,speaker_score=None,adj_score=None)
        self.save(entry=self.entry(participants=[adj,self.speaker('bob',score=60)]))
        for field, value in [('adj_score',0),('adj_score',10.1),('adj_score',8.49),('speaker_score',75)]:
            self.save(entry=self.entry(participants=[dict(adj,**{field:value})]),success=False)
        for score in [0,59,101,75.49]:
            self.save(entry=self.entry(round_label=str(score),participants=[self.speaker('alice',score=score)]),success=False)
        self.save(entry=self.entry(round_label='BP Adjs',format='BP',participants=[dict(adj,adj_score=7.5)]+[dict(adj,member_key=n) for n in ['bob','carol','dave','eve','frank','grace','hana','ivan']]))

    def test_missing_unknown_duplicate_and_wrong_role_rejected(self):
        for entry in [self.entry(motion=''),self.entry(format=None),self.entry(debated_on='2999-01-01'),self.entry(participants=[self.speaker('bob')]),self.entry(participants=[self.speaker('alice'),self.speaker('made up')]),self.entry(participants=[self.speaker('alice'),self.speaker('alice',2)]),self.entry(participants=[dict(self.speaker('alice'),role='Other')])]:
            self.save(entry=entry,success=False)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'0')
        self.sql(self.query(6,self.entry()),success=False)
        self.sql(self.query(7,self.entry()),success=False)

    def test_rounds_do_not_collapse_and_text_normalization_does_merge(self):
        game=self.save()
        self.assertEqual(game,self.save(entry=self.entry(opponent=' OTHER  society ',motion='This House would TEST its code.')))
        self.assertNotEqual(game,self.save(entry=self.entry(round_label='R2 A')))

    def test_conflicting_scores_teams_and_infoslides_never_overwrite(self):
        game=self.save(entry=self.entry(participants=[self.speaker('alice',score=75),self.speaker('bob')]))
        for entry in [self.entry(participants=[self.speaker('alice',score=76)]),self.entry(participants=[self.speaker('alice',2)]),self.entry(info_slide='Different context'),self.entry(debate_id=game,motion='Different motion')]:
            self.save(entry=entry,success=False)
        self.assertEqual(self.scalar("SELECT speaker_score FROM public.dk_cross_participants WHERE member_key='alice'"),'75')

    def test_confirm_and_retract_are_owner_only_and_cannot_overfill(self):
        game=self.save()
        self.sql(self.as_user(3,f"SELECT public.dk_cross_confirm('{game}')"),success=False)
        self.sql(self.as_user(2,f"SELECT public.dk_cross_confirm('{game}')"))
        self.sql(self.as_user(2,f"SELECT public.dk_cross_retract('{game}')"))
        self.save(entry=self.entry(participants=[self.speaker('alice'),self.speaker('carol'),self.speaker('dave')]))
        self.sql(self.as_user(2,f"SELECT public.dk_cross_confirm('{game}')"),success=False)
        self.save(entry=self.entry(participants=[self.speaker('alice'),self.speaker('bob')]))
        self.assertEqual(self.scalar("SELECT withdrawn FROM public.dk_cross_participants WHERE member_key='bob'"),'t')

    def test_public_projection_and_private_tables(self):
        self.save()
        output=self.sql('SET ROLE anon; SELECT row_to_json(d) FROM public.dk_cross_debates_feed() d').stdout
        row=json.loads(next(line for line in output.splitlines() if line.startswith('{')))
        self.assertEqual(set(row),{'id','debated_on','opponent','format','round_label','motion','info_slide','participants'})
        self.assertNotIn('user_id',output);self.assertNotIn('created_by',output);self.assertNotIn('submitted_by',output)
        for table in ['dk_profiles','dk_cross_roster','dk_cross_debates','dk_cross_participants']:
            self.sql(f'SET ROLE anon; SELECT * FROM public.{table}',success=False)
            if table!='dk_profiles':self.sql(self.as_user(1,f'SELECT * FROM public.{table}'),success=False)
        self.sql("SET ROLE anon; SELECT public.dk_cross_submit('{}')",success=False)
        self.assertIn('permission denied',self.sql("SET ROLE anon; SELECT public.dk_cross_submit('{}')",success=False).stderr)
        for function in ["dk_cross_actor()","dk_cross_key('Alice')"]:
            self.sql(f'SET ROLE anon; SELECT public.{function}',success=False)
            self.sql(self.as_user(1,f'SELECT public.{function}'),success=False)

    def test_concurrent_team_submissions_share_a_single_debate(self):
        commands=[self.query(1,self.entry()),self.query(2,self.entry())]
        processes=[subprocess.Popen(self.command(),stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True) for _ in commands]
        for process,command in zip(processes,commands):
            process.stdin.write('BEGIN; '+command+' SELECT pg_sleep(.3); COMMIT;');process.stdin.close()
        outcomes=[p.wait(timeout=20) for p in processes]
        errors=[]
        for p in processes:errors.append(p.stderr.read());p.stdout.close();p.stderr.close()
        self.assertEqual(outcomes,[0,0],errors)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_debates'),'1')
        self.assertEqual(self.scalar('SELECT count(*) FROM public.dk_cross_participants WHERE confirmed'),'2')
