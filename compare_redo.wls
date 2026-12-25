#!/usr/bin/env wolframscript
(* compare_redo.wls

   For rings that were computed again with "negishi_search.sh redo": shows the counts of the
   results from before (the newest before_redo_* folder of the ring) next to the new ones.

   On Negishi (it has no wolframscript):
     ./negishi_search.sh compare                               every ring with a before_redo folder
     ./negishi_search.sh compare CODE ...                      only these rings, with all counts
   Elsewhere:
     wolframscript -file compare_redo.wls BASEDIR [CODE ...]

   BASEDIR is the folder with the ring folders (the clone of FusionCatSearch).
   Only reads summary.wxf files and needs no Anyonica. Takes a few seconds. *)

(* negishi_search.sh passes the arguments in an environment variable, one per line, because
   $ScriptCommandLine is empty when the kernel is started as "wolfram -script" *)
args =
	With[ { env = Environment[ "FCS_COMPARE_ARGS" ] },
		Which[
			StringQ @ env && env =!= "",     StringSplit[ env, "\n" ],
			Length @ $ScriptCommandLine > 0, Rest @ $ScriptCommandLine,
			True,                            { }
		]
	];
If[ Length @ args < 1,
	Print[ "usage: ./negishi_search.sh compare [CODE ...]   or: wolframscript -file compare_redo.wls BASEDIR [CODE ...]" ]; Exit[ 11 ]
];
basedir = ExpandFileName @ First @ args;
If[ !DirectoryQ @ basedir, Print[ "no folder ", basedir ]; Exit[ 11 ] ];

(* the entries of summary.wxf that are compared; all but the first two are lists with
   one entry per pentagon solution *)
keys = { "NumRawPentagon", "NumPentagon", "UnitaryGauge", "NumHexagon", "NumPivotal", "NumFull" };

codeQ[ s_ ] := StringMatchQ[ s, DigitCharacter .. ~~ ( "_" ~~ DigitCharacter .. ) .. ];

(* the newest before_redo_* folder of a ring, or None *)
oldDir[ code_ ] :=
	With[ { d = Sort @ Select[ FileNames[ "before_redo_*", FileNameJoin @ { basedir, code } ], DirectoryQ ] },
		If[ d === { }, None, Last @ d ]
	];

read[ f_ ] :=
	If[ FileExistsQ @ f,
		With[ { s = Quiet @ Check[ Import[ f, "WXF" ], $Failed ] }, If[ AssociationQ @ s, s, $Failed ] ],
		Missing[ ]
	];

named = Length @ args > 1;
codes =
	If[ named,
		Rest @ args,
		SortBy[
			Select[ FileNameTake[ #, -1 ]& /@ Select[ FileNames[ "*", basedir ], DirectoryQ ], codeQ[ # ] && oldDir[ # ] =!= None & ],
			FromDigits /@ StringSplit[ #, "_" ] &
		]
	];

(* "same", "order" (the same numbers in another order) or "different" *)
compare[ a_, b_ ] :=
	Which[
		a === b, "same",
		ListQ @ a && ListQ @ b && Sort @ a === Sort @ b, "order",
		True, "different"
	];

line[ key_, label_, val_ ] := Print[ "    ", StringPadRight[ key, 16 ], StringPadRight[ label, 8 ], ToString[ val, InputForm ] ];

count = <| "different" -> 0, "order" -> 0, "same" -> 0, "open" -> 0 |>;

show[ code_ ] :=
	Module[ { od, new, old, res, worst, failed, bad },
		If[ !codeQ @ code, count[ "open" ]++; Print[ code, ": not a code" ]; Return[ ] ];
		od  = oldDir @ code;
		new = read @ FileNameJoin @ { basedir, code, "summary.wxf" };
		old = If[ od === None, Missing[ ], read @ FileNameJoin @ { od, "summary.wxf" } ];
		If[ !AssociationQ @ new,
			count[ "open" ]++;
			failed = FileNameJoin @ { basedir, code, "failed.txt" };
			Print[ code, ": ",
				Which[
					new === $Failed,      "its new summary.wxf cannot be read",
					FileExistsQ @ failed, "no new summary.wxf (failed.txt says " <> StringTrim @ ReadString @ failed <> ")",
					True,                 "no new summary.wxf yet"
				] ];
			Return[ ]
		];
		(* UnitaryGaugeQ must have given True or False for every pentagon solution *)
		bad = !MatchQ[ new[ "UnitaryGauge" ], { ( True | False ) ... } ];
		If[ !AssociationQ @ old,
			count[ "open" ]++;
			Print[ code, ": nothing to compare with (",
				If[ od === None, "no before_redo folder", "no readable summary.wxf in " <> FileNameTake[ od, -1 ] ], ")" ];
			If[ named, Do[ line[ k, "now", Lookup[ new, k, "missing" ] ], { k, keys } ] ];
			If[ bad, Print[ "    WARNING: UnitaryGauge does not hold only True and False" ] ];
			Return[ ]
		];
		res   = AssociationMap[ compare[ Lookup[ old, #, "missing" ], Lookup[ new, #, "missing" ] ]&, keys ];
		worst = Which[ MemberQ[ Values @ res, "different" ], "different", MemberQ[ Values @ res, "order" ], "order", True, "same" ];
		count[ worst ]++;
		Print[ code, ": ",
			Switch[ worst,
				"different", "DIFFERENT",
				"order",     "the same numbers in another order",
				_,           "the same" ],
			"   (before: ", FileNameTake[ od, -1 ], ")" ];
		Do[
			If[ named || res[ k ] =!= "same",
				line[ k, "before", Lookup[ old, k, "missing" ] ];
				line[ "", "now", Lookup[ new, k, "missing" ] ]
			],
			{ k, keys }
		];
		If[ bad, Print[ "    WARNING: UnitaryGauge does not hold only True and False" ] ];
	];

Scan[ show, codes ];

Print[ ];
Print[ Length @ codes, " ring(s): ",
	count[ "different" ], " different, ",
	count[ "order" ], " the same numbers in another order, ",
	count[ "same" ], " the same, ",
	count[ "open" ], " without two summaries to compare" ];
