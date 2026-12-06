% Dependency-aware (incremental) verification for Ueber.
%
% Ueber verifies every declaration on every run. This file records, for each
% check, what it depends on, so that after a change only the affected checks
% need to run again. Ueber itself is not changed: this file calls Ueber's own
% well-formedness and verification predicates, as ueberMain.pro does.
%
% Two entry points, both after main.pro has loaded everything in session mode:
%
%   trace: load the repository and run all checks once, recording what the
%   loading executes and each check's result and dependencies
%     swipl -q -g "['.github/ci/ueber-deps.pl'],ueberDeps:load('main.pro'),ueberDeps:trace('DEPS'),halt" -- session
%
%   select: given the DEPS file of an earlier commit and the files changed
%   since then, list the checks of the current commit that must run again;
%   with "run" among the arguments, also run them
%     swipl -q -f main.pro -g "['.github/ci/ueber-deps.pl'],ueberDeps:select_checks('DEPS','CHANGED','OUT'),halt" -- session [run]
%
% DEPS is a file of Prolog terms. CHANGED lists one changed path per line
% (git diff --name-only --no-renames BASE). OUT is tab-separated, see select_checks/3.
%
% What a check depends on (its keys)
%
%   file(F)   a file the check reads: the files in the declaration, the file
%             arguments of the membership, function, normalization and
%             equivalence declarations it uses, every file it opens while it
%             runs, and the source files of every Prolog predicate it executes
%   dir(D)    the directory of a Java, Python or Haskell implementation (the
%             foreign program may read anything in it), and lib/Haskell
%   pred(P)   a repository-defined Prolog predicate the check executes. YAS
%             loads all Prolog files into one namespace, so a file may add to
%             or replace a predicate defined elsewhere; a changed Prolog file
%             therefore affects every predicate it defines before or after
%             the change, not only those found in it during the trace
%   decl(K)   a declaration the check consults: the memberships,
%             normalizations and equivalences of its languages, the function
%             it applies, the declared languages of its files
%   dyn(P)    Ueber's declaration tables (udeclaration/2, hdeclaration/2), for
%             checks that read them directly (the dump of all declarations)
%
% The executed predicates are taken from SWI-Prolog's profiler (exact call
% counts), the opened files from a wrapper around open/3 and open/4. Like
% Ekstazi (Gligoric et al. 2015) this is a dynamic, file-level analysis: if
% nothing a check used has changed, the check is assumed to give the same
% result again. This relies on checks being deterministic.
%
% Not selective (always a full run): changes to Ueber itself, to how
% declarations are collected, or to the toolchain (meta_path/1), and changes
% to code that runs while the repository is loaded. Loading is not only
% consulting: YAS's EL rules, for example, are quasi-quotations that EGL's
% parser parses at load time, so EL's checks depend on EGL's parser without
% ever calling it. load/1 records such load-time code and the files it reads.

:- module(ueberDeps, []).
:- use_module(library(lists)).
:- use_module(library(apply)).
:- use_module(library(pairs)).
:- use_module(library(readutil)).
:- use_module(library(prolog_wrap)).
:- use_module(library(ordsets)).
:- use_module(library(assoc)).
:- use_module(library(yall)).
:- use_module(library(aggregate)).

:- dynamic opened/1, pred_files_memo/2, root/1, load_info/2.

% ---------------------------------------------------------------- load

% Consult main.pro (or another entry file) with the profiler and the open
% wrapper on, and keep the repository predicates executed and the
% non-source files read while loading.
load(Main) :-
    set_root,
    retractall(load_info(_, _)),
    wrap_open,
    retractall(opened(_)),
    reset_profiler,
    profiler(_, cputime),
    consult(user:Main),
    profiler(_, false),
    unwrap_open,
    profile_data(Data),
    get_dict(nodes, Data, Nodes),
    findall(P, ( member(N, Nodes), get_dict(predicate, N, P), P \= ueberDeps:_,
                 pred_files(P, Fs), Fs \== [] ), Ps0),
    sort(Ps0, Preds),
    findall(F, ( opened(F), \+ is_declaration_or_source(F) ), Fs1),
    sort(Fs1, Files),
    assertz(load_info(Preds, Files)).

% Prolog sources are covered by their predicates, .ueber and .hinzu files by
% comparing the declarations they produce.
is_declaration_or_source(F) :-
    file_name_extension(_, Ext, F),
    memberchk(Ext, [pro, dcg, pl, ueber, hinzu]).

% ---------------------------------------------------------------- trace

trace(File) :-
    set_root,
    findall(D, user:udeclaration(D, _), Ds),
    user:initTesting,
    nb_setval(tmp, 0),
    wrap_open,
    get_time(T0),
    trace_all(Ds, Ds, 1, Entries),
    get_time(T1),
    unwrap_open,
    Seconds is T1 - T0,
    file_preds(FilePreds),
    hdeclarations(Hs),
    setup_call_cleanup(open(File, write, S),
        write_deps(S, Entries, FilePreds, Hs, Seconds),
        close(S)).

trace_all([], _, _, []).
trace_all([D|Rest], Ds, I, [entry(I, D, Ok, Result, Keys, Ms)|Entries]) :-
    ( catch(ueberOk:ok(Ds, D), _, fail) -> Ok = ok ; Ok = fail ),
    get_time(T0),
    traced(user:callVerify(Ds, D), Result, Preds, Files),
    get_time(T1),
    Ms is round(1000 * (T1 - T0)),
    static_keys(Ds, D, Static),
    code_keys(Preds, Code),
    maplist([F, file(F)]>>true, Files, Read),
    append([Static, Code, Read], Keys0),
    sort(Keys0, Keys),
    I1 is I + 1,
    trace_all(Rest, Ds, I1, Entries).

% Run a goal, recording the predicates it executed and the files it opened.
traced(Goal, Result, Preds, Files) :-
    retractall(opened(_)),
    reset_profiler,
    profiler(_, cputime),
    (   catch(Goal, _, (Result = error))
    ->  ( var(Result) -> Result = verified ; true )
    ;   Result = fail
    ),
    profiler(_, false),
    profile_data(Data),
    get_dict(nodes, Data, Nodes),
    findall(P, ( member(N, Nodes), get_dict(predicate, N, P) ), Preds),
    findall(F, opened(F), Fs0),
    sort(Fs0, Files).

wrap_open :-
    wrap_predicate(system:open(F, M, _), ueber_deps, W, (ueberDeps:note_open(F, M), W)),
    wrap_predicate(system:open(F, M, _, _), ueber_deps, W2, (ueberDeps:note_open(F, M), W2)).
unwrap_open :-
    unwrap_predicate(system:open/3, ueber_deps),
    unwrap_predicate(system:open/4, ueber_deps).

note_open(F, read) :- atomic(F), rel(F, R), \+ sub_atom(R, 0, _, _, 'tmp/'), !, assertz(opened(R)).
note_open(_, _).

% Keys from the executed predicates: the repository files their clauses
% come from, the predicates themselves, and Ueber's declaration tables
% (this file's own predicates, which run during the trace, are left out).
code_keys(Preds, Keys) :-
    findall(K, ( member(P, Preds), P \= ueberDeps:_, code_key(P, K) ), Keys).

code_key(P, dyn(P)) :- dyn_table(P).
code_key(P, K) :-
    pred_files(P, Fs), Fs \== [],
    ( K = pred(P) ; member(F, Fs), K = file(F) ).

% Hinzu's declarations (older commits have none).
hdeclarations(Hs) :-
    (   current_predicate(user:hdeclaration/2)
    ->  findall(H, user:hdeclaration(H, _), Hs0), msort(Hs0, Hs)
    ;   Hs = []
    ).

dyn_table(user:udeclaration/2).
dyn_table(user:hdeclaration/2).

pred_files(P, Fs) :- pred_files_memo(P, Fs), !.
pred_files(M:N/A, Fs) :-
    functor(H, N, A),
    findall(F, ( catch(clause(M:H, _, Ref), _, fail),
                 clause_property(Ref, file(Abs)), rel(Abs, F) ), Fs0),
    sort(Fs0, Fs),
    assertz(pred_files_memo(M:N/A, Fs)).
pred_files(_, []).

% Which predicates each repository source file defines (or adds clauses to).
file_preds(Pairs) :-
    findall(F-(M:N/A),
            ( source_file(Abs), rel(Abs, F), source_file(M:H, Abs),
              functor(H, N, A) ),
            Ps0),
    sort(Ps0, Ps),
    group_pairs_by_key(Ps, Pairs).

% Keys known from the declaration itself.
static_keys(Ds, elementOf(F, L), Keys) :- !,
    findall(B, user:languageTowardsBase(L, B), Bs),
    findall(K, ( K = file(F) ; K = decl(file(F))
               ; member(B, Bs), language_keys(Ds, B, [membership, normalization], K) ), Keys).
static_keys(Ds, notElementOf(F, L), Keys) :- !,
    findall(K, ( K = file(F) ; K = decl(file(F))
               ; language_keys(Ds, L, [membership], K) ), Keys).
static_keys(Ds, mapsTo(R, InFs, OutFs), Keys) :- !,
    append(InFs, OutFs, Fs),
    findall(K, ( member(F, Fs), ( K = file(F) ; K = decl(file(F)) ) ), FileKeys),
    findall(K, ( K = decl(function(R))
               ; member(function(R, _, _, P, Args), Ds), arg_key(P, Args, K) ), FunKeys),
    findall(K, ( member(F, Fs), member(elementOf(F, L), Ds), user:languageTowardsBase(L, B),
                 language_keys(Ds, B, [normalization, equivalence], K) ), LangKeys),
    append([FileKeys, FunKeys, LangKeys], Keys).
static_keys(_, _, []).

language_keys(Ds, L, Kinds, K) :-
    member(Kind, Kinds),
    (   K1 =.. [Kind, L], K = decl(K1)
    ;   D =.. [Kind, L, P, Args], member(D, Ds), arg_key(P, Args, K)
    ).

% A declaration's arguments name files and, for Java, Python and Haskell,
% the directory of the implementation.
arg_key(P, Args, K) :-
    (   member(A, Args), atom(A), rel(A, R),
        ( exists_file(A) -> K = file(R) ; exists_directory(A) -> K = dir(R) )
    ;   functor(P, java, _), K = file('lib/Java/antlr-4.5.3-complete.jar')
    ;   functor(P, haskell, _), K = dir('lib/Haskell')
    ).

% What a changed declaration affects.
decl_key(membership(L, _, _), decl(membership(L))).
decl_key(normalization(L, _, _), decl(normalization(L))).
decl_key(equivalence(L, _, _), decl(equivalence(L))).
decl_key(function(R, _, _, _, _), decl(function(R))).
decl_key(elementOf(F, _), decl(file(F))).
decl_key(notElementOf(F, _), decl(file(F))).
decl_key(language(L), decl(language(L))).

% Changes here alter the meta level: how declarations are collected and
% checked (Ueber, its macros, Hinzu's typing, the Prolog library), or the
% toolchain. A dependency map recorded by the old meta level cannot be
% trusted for them, so everything runs. This is the bootstrapping problem of
% the Ueber paper (section 9) made into a rule.
meta_path(P) :- member(Prefix, ['main.pro', 'lib/Prolog/', 'languages/Ueber/macros/',
                                'languages/Hinzu/', '.github/', 'Dockerfile', 'Makefile']),
                sub_atom(P, 0, _, _, Prefix), !.
meta_path(P) :- atom_concat('languages/Ueber/', Rest, P), \+ sub_atom(Rest, _, _, _, '/'),
                file_name_extension(_, pro, Rest).

write_deps(S, Entries, FilePreds, Hs, Seconds) :-
    format(S, "% Written by .github/ci/ueber-deps.pl (trace)~n", []),
    format(S, "~q.~n", [seconds(Seconds)]),
    format(S, "~q.~n", [hdeclarations(Hs)]),
    (   load_info(LPs, LFs) -> format(S, "~q.~n", [load(LPs, LFs)]) ; true ),
    write_terms(S, Entries),
    findall(file_preds(F, Ps), member(F-Ps, FilePreds), FPs),
    write_terms(S, FPs).

write_terms(_, []).
write_terms(S, [T|Ts]) :- format(S, "~q.~n", [T]), write_terms(S, Ts).

% ---------------------------------------------------------------- select

% select_checks/3 writes OUT, one line per check of the current commit, in order:
%   INDEX<TAB>SELECTED<TAB>REASON<TAB>DECLARATION
% with SELECTED yes or no and REASON one of: full (meta-level change),
% new (declaration not in the base), changed (a key it depends on changed),
% unchanged. With "run", two further columns: the well-formedness result
% (ok/fail) and the verification result (verified/fail/error/-) of each
% selected check. A summary goes to standard error.
select_checks(DepsFile, ChangedFile, Out) :-
    selection(DepsFile, ChangedFile, Ds, Decisions, Full),
    (   user:mode(run) -> run_selected(Ds, Decisions, Rows) ; Rows = Decisions ),
    setup_call_cleanup(open(Out, write, S), write_rows(S, Rows), close(S)),
    summary(Rows, Full).

% Decisions: row(Declaration, yes/no, Reason) per check of the current
% commit; Full: the changed path that forces a full run, or none.
selection(DepsFile, ChangedFile, Ds, Decisions, Full) :-
    set_root,
    read_deps(DepsFile, Entries, BaseFilePreds, BaseHs, Load),
    read_changed(ChangedFile, Changed),
    findall(D, user:udeclaration(D, _), Ds),
    (   member(P, Changed), full_run(P, Load, BaseFilePreds)
    ->  Full = P
    ;   Full = none
    ),
    changed_keys(Changed, Entries, BaseFilePreds, BaseHs, Ds, Keys),
    base_keys(Entries, BaseKeys),
    decide(Ds, Ds, Full, Keys, BaseKeys, Decisions).

% ---------------------------------------------------------------- shadow

% Check the selection against a full run, for CI: trace the current commit
% (a full run, which also gives the next commit its map), select with the
% earlier map, and compare. A check whose outcome (well-formedness,
% verification) differs from the earlier commit's, or that is new, must
% have been selected; otherwise the selection missed it. Writes a Markdown
% summary to REPORT and fails if anything was missed.
%   swipl -q -g "['.github/ci/ueber-deps.pl'],ueberDeps:load('main.pro'),ueberDeps:shadow('BASE','CHANGED','DEPS','REPORT'),halt" -- session
shadow(BaseFile, ChangedFile, DepsFile, Report) :-
    trace(DepsFile),
    selection(BaseFile, ChangedFile, _, Decisions, Full),
    read_deps(BaseFile, BaseEntries, _, _, _),
    read_deps(DepsFile, Entries, _, _, _),
    findall(D-(O-R), member(entry(_, D, O, R, _, _), BaseEntries), BasePairs0),
    keysort_first(BasePairs0, BasePairs), list_to_assoc(BasePairs, Before),
    shadow_rows(Entries, Decisions, Before, 0-0-0-0-0, Sel-Changed-Missed-MsAll-MsSel, MissedDs),
    length(Entries, N),
    read_changed(ChangedFile, Paths), length(Paths, NPaths),
    setup_call_cleanup(open(Report, write, S),
        shadow_report(S, N, NPaths, Sel, Changed, Missed, MsAll, MsSel, Full, MissedDs),
        close(S)),
    Missed =:= 0.

shadow_rows([], [], _, Acc, Acc, []).
shadow_rows([entry(_, D, O, R, _, Ms)|Es], [row(_, Sel, _)|Rows], Before, S0-C0-M0-A0-B0, Out, Missed) :-
    (   get_assoc(D, Before, Old), Old == O-R -> Ch = 0 ; Ch = 1 ),
    ( Sel == yes -> S1 is S0 + 1, B1 is B0 + Ms ; S1 = S0, B1 = B0 ),
    C1 is C0 + Ch, A1 is A0 + Ms,
    (   Ch =:= 1, Sel == no -> M1 is M0 + 1, Missed = [D|Missed1] ; M1 = M0, Missed = Missed1 ),
    shadow_rows(Es, Rows, Before, S1-C1-M1-A1-B1, Out, Missed1).

shadow_report(S, N, NPaths, Sel, Changed, Missed, MsAll, MsSel, Full, MissedDs) :-
    ( Missed =:= 0 -> Result = "PASS" ; Result = "FAIL" ),
    format(S, "## Incremental verification, checked against a full run: ~w~n~n", [Result]),
    format(S, "~w files changed since the earlier commit. ", [NPaths]),
    (   Full == none
    ->  Share is 100 * Sel / max(1, N),
        format(S, "The selection would rerun **~w of ~w checks** (~1f%).~n~n", [Sel, N, Share])
    ;   format(S, "Full run required (`~w` changed): ~w of ~w checks.~n~n", [Full, Sel, N])
    ),
    format(S, "| | Checks |~n|---|---:|~n", []),
    format(S, "| Outcome changed since the earlier commit (or new) | ~w |~n", [Changed]),
    format(S, "| Of those, not selected (**missed**) | ~w |~n", [Missed]),
    format(S, "| Time of the selected checks, of all checks (traced) | ~w ms of ~w ms |~n~n", [MsSel, MsAll]),
    (   MissedDs == [] -> true
    ;   format(S, "Missed:~n~n", []),
        missed_lines(S, MissedDs), nl(S)
    ).

missed_lines(_, []).
missed_lines(S, [D|Ds]) :- format(S, "- `~q`~n", [D]), missed_lines(S, Ds).

read_deps(File, Entries, FilePreds, Hs, Load) :-
    read_file_to_terms(File, Terms, []),
    ( member(load(LPs, LFs), Terms) -> Load = load(LPs, LFs) ; Load = none ),
    findall(entry(I, D, O, R, K, M), member(entry(I, D, O, R, K, M), Terms), Entries),
    findall(F-Ps, member(file_preds(F, Ps), Terms), FilePreds),
    ( member(hdeclarations(Hs), Terms) -> true ; Hs = [] ).

% A change that needs a full run: the meta level, a file read while
% loading, or a Prolog file defining (before or after the change) code that
% runs while loading. Without a load record (trace without load/1), every
% Prolog file counts as load-time code.
full_run(P, _, _) :- meta_path(P), !.
full_run(P, none, _) :- !, is_source(P).
full_run(P, load(_, Files), _) :- memberchk(P, Files), !.
full_run(P, load(Preds, _), BaseFilePreds) :-
    is_source(P),
    ( member(P-Ps, BaseFilePreds) ; head_preds(P, Ps) ),
    member(Pr, Ps), memberchk(Pr, Preds), !.

read_changed(File, Paths) :-
    read_file_to_string(File, S, []),
    split_string(S, "\n", "\r ", Parts),
    findall(P, ( member(Part, Parts), Part \== "", atom_string(P, Part) ), Paths).

% The keys a change affects.
changed_keys(Changed, Entries, BaseFilePreds, BaseHs, Ds, Keys) :-
    findall(K, ( member(P, Changed),
                 ( K = file(P)
                 ; parent_dir(P, Dir), K = dir(Dir)
                 ; is_source(P), ( member(P-Ps, BaseFilePreds) ; head_preds(P, Ps) ),
                   member(Pr, Ps), K = pred(Pr) ) ),
            FileKeys),
    findall(D, member(entry(_, D, _, _, _, _), Entries), Base0),
    sort(Base0, Base), sort(Ds, Head),
    ord_symdiff(Base, Head, DiffDecls),
    findall(K, ( member(D, DiffDecls), decl_key(D, K) ), DeclKeys),
    ( DiffDecls \== [] -> UKeys = [dyn(user:udeclaration/2)] ; UKeys = [] ),
    hdeclarations(Hs),
    ( Hs \== BaseHs -> HKeys = [dyn(user:hdeclaration/2)] ; HKeys = [] ),
    append([FileKeys, DeclKeys, UKeys, HKeys], Keys0),
    sort(Keys0, Keys).

is_source(P) :- file_name_extension(_, Ext, P), memberchk(Ext, [pro, dcg, pl]).

head_preds(P, Ps) :-
    absolute_file_name(P, Abs),
    findall(M:N/A, ( source_file(M:H, Abs), functor(H, N, A) ), Ps0),
    sort(Ps0, Ps).

parent_dir(P, Dir) :-
    atomic_list_concat(Parts, '/', P),
    append(DirParts, [_], Parts), DirParts \== [],
    append(Prefix, _, DirParts), Prefix \== [],
    atomic_list_concat(Prefix, '/', Dir).

% Keys of each declaration in the base (first occurrence).
base_keys(Entries, Assoc) :-
    findall(D-K, member(entry(_, D, _, _, K, _), Entries), Pairs0),
    keysort_first(Pairs0, Pairs),
    list_to_assoc(Pairs, Assoc).

keysort_first(Pairs0, Pairs) :-
    msort(Pairs0, Sorted),
    first_per_key(Sorted, Pairs).
first_per_key([], []).
first_per_key([K-V|Rest], [K-V|Out]) :-
    drop_key(K, Rest, Rest1),
    first_per_key(Rest1, Out).
drop_key(K, [K2-_|Rest], Rest1) :- K2 == K, !, drop_key(K, Rest, Rest1).
drop_key(_, Rest, Rest).

decide([], _, _, _, _, []).
decide([D|Rest], Ds, Full, Keys, BaseKeys, [row(D, Sel, Reason)|Rows]) :-
    (   Full \== none -> Sel = yes, Reason = full
    ;   \+ get_assoc(D, BaseKeys, _) -> Sel = yes, Reason = new
    ;   get_assoc(D, BaseKeys, Old),
        static_keys(Ds, D, New0), sort(New0, New),
        ord_union(Old, New, Mine),
        ord_intersect(Mine, Keys) -> Sel = yes, Reason = changed
    ;   Sel = no, Reason = unchanged
    ),
    decide(Rest, Ds, Full, Keys, BaseKeys, Rows).

run_selected(Ds, Decisions, Rows) :-
    user:initTesting,
    nb_setval(tmp, 0),
    maplist(run_row(Ds), Decisions, Rows).

run_row(_, row(D, no, R), row(D, no, R, '-', '-')) :- !.
run_row(Ds, row(D, yes, R), row(D, yes, R, Ok, Result)) :-
    ( catch(ueberOk:ok(Ds, D), _, fail) -> Ok = ok ; Ok = fail ),
    (   catch(user:callVerify(Ds, D), _, (Result = error))
    ->  ( var(Result) -> Result = verified ; true )
    ;   Result = fail
    ).

write_rows(S, Rows) :- write_rows(S, Rows, 1).
write_rows(_, [], _).
write_rows(S, [Row|Rows], I) :-
    Row =.. [row, D|Cols],
    atomic_list_concat(Cols, '\t', C),
    format(S, "~w\t~w\t~q~n", [I, C, D]),
    I1 is I + 1,
    write_rows(S, Rows, I1).

summary(Rows, Full) :-
    length(Rows, N),
    aggregate_all(count, ( member(R, Rows), arg(2, R, yes) ), Sel),
    format(user_error, "Selected ~w of ~w checks", [Sel, N]),
    ( Full \== none -> format(user_error, " (full run: ~w changed)", [Full]) ; true ),
    nl(user_error),
    aggregate_all(count, ( member(R, Rows), R = row(_, yes, _, _, V), V \== verified ), Bad),
    ( Bad > 0 -> format(user_error, "~w selected check(s) did not verify~n", [Bad]) ; true ).

% ---------------------------------------------------------------- paths

set_root :-
    retractall(root(_)),
    working_directory(W, W),
    assertz(root(W)).

% Path relative to the repository root, or fail if outside it.
rel(Path, Rel) :-
    root(Root),
    catch(absolute_file_name(Path, Abs), _, fail),
    atom_concat(Root, Rel0, Abs), !,
    Rel = Rel0.
