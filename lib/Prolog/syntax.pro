:- op(899, xfx, (&)).
:- op(900, xfx, (=>)).
:- op(900, xfx, (~>)).
:- op(500, fx, (#)).
% SWI-Prolog 7.7.25 and later declare 'table' as a prefix operator (for
% tabling). DDL uses table as an ordinary atom, and YAS does not use
% tabling, so the operator is removed here.
:- op(0, fx, table).

