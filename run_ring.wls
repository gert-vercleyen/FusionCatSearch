#!/usr/bin/env wolframscript
(* ::Package:: *)

(* run_ring.wls

   Computes the fusion categories of ONE multiplicity-free fusion ring and stops.
   It is started by supervise.sh, once per ring, but can also be run by hand:

       wolframscript -file run_ring.wls CODE BASEDIR [MAXMEMORYBYTES]

   CODE            the ring's code with underscores, e.g. 6_1_0_5 for {6,1,0,5}
   BASEDIR         directory that holds one folder per ring (the git repository)
   MAXMEMORYBYTES  optional, default 96*10^9. Keep it below the memory of the machine

   The stages are the same as in finding_cats.wl and are checkpointed, so a rerun
   after a crash continues after the last finished stage.

   Exit codes (read by supervise.sh):
     0   finished, summary.wxf written
     3   out of memory (MemoryConstrained gave up)
     4   aborted
     10  Anyonica could not be loaded (licence, installation, ...): not the ring's fault
     11  wrong command-line arguments
   A kernel that dies gives some other code; supervise.sh treats that as a crash. *)

$HistoryLength = 0;

(* ---------- arguments ---------- *)

(* $ScriptCommandLine is {script, arg1, arg2, ...} *)
args = Rest @ $ScriptCommandLine;

If[
	Length @ args < 2 || !StringMatchQ[ args[[1]], RegularExpression[ "[0-9]+(_[0-9]+)*" ] ],
	Print[ "Usage: wolframscript -file run_ring.wls CODE BASEDIR [MAXMEMORYBYTES]   (CODE like 6_1_0_5)" ];
	Exit[ 11 ]
];

code     = ToExpression /@ StringSplit[ args[[1]], "_" ];
$basedir = ExpandFileName @ args[[2]];

$maxMemory =
	If[
		Length @ args >= 3 && StringMatchQ[ args[[3]], DigitCharacter.. ],
		ToExpression @ args[[3]],
		96 * 10^9
	];

(* ---------- package ---------- *)

Get @ "Anyonica`";

If[
	!MemberQ[ $Packages, "Anyonica`" ],
	Print[ "Could not load Anyonica" ];
	Exit[ 10 ]
];


(* ---------- helpers, as in finding_cats.wl ---------- *)

codetostring[ c_ ] := StringRiffle[ ToString /@ c, "_" ];

stage[ s_ ] := Print[ DateString[ "ISODateTime" ], " ", s ];

(* Evaluates body only if file does not exist yet. The result is first written under another
   name: a file with the final name is always complete, also if the kernel dies while writing *)
SetAttributes[ checkpoint, HoldRest ];
checkpoint[ file_, body_ ] :=
	If[
		FileExistsQ @ file,
		Import @ file,
		With[ { result = body },
			Export[ file <> ".tmp", result, "WXF" ];
			RenameFile[ file <> ".tmp", file, OverwriteTarget -> True ];
			result
		]
	];

(* Empty directory for the log of a stage that is (re)computed *)
freshDirectory[ dir_ ] :=
	(
		If[ DirectoryQ @ dir, DeleteDirectory[ dir, DeleteContents -> True ] ];
		dir
	);

computeRing[ code_, dir_ ] :=
	Module[ { r, file, t0, t1, t2, t3, t4, rawSol, pentSol, hexSol0, hexSol, pivSol, fullSol },
		r    = FRBC @ code;
		file = FileNameJoin @ { dir, # }&;

		(* Stage 0: output of the solver, saved before anything else is done with it *)
		stage[ "stage 0: raw pentagon solutions" ];
		{ t0, rawSol } =
			checkpoint[
				file @ "raw_pentagon_solutions.wxf",
				(
					freshDirectory @ file @ "log_pentagon";
					AbsoluteTiming @
					PrintLog[
						SPE @ r,
						"Directory" -> file @ "log_pentagon",
						"FileName" -> "log.nb",
						"OpenNotebook" -> False
					]
				)
			];

		(* Stage 1: fusion categories.
		   From Anyonica 0.9.29.0 on, DeleteEquivalentSolutions itself deals with solutions whose
		   zeros are at different positions, and also compares solutions whose zero patterns are
		   mapped to each other by an automorphism of the ring. Do not run this with an older
		   Anyonica: there it aborts on such solutions *)
		stage[ "stage 1: unique pentagon solutions" ];
		{ t1, pentSol } =
			checkpoint[
				file @ "unique_pentagon_solutions.wxf",
				AbsoluteTiming @
				SimplifyValues[RootReduce][
					ToUnitaryGauge[ r, # ]& /@ DeleteEquivalentSolutions[ rawSol, r ]
				]
			];

		(* Stage 2: braided fusion categories. hexSol0[[i]] are the braidings of pentSol[[i]] *)
		stage[ "stage 2: hexagon solutions" ];
		{ t2, hexSol0 } =
			checkpoint[
				file @ "unique_hexagon_solutions.wxf",
				(
					freshDirectory @ file @ "log_hexagon";
					AbsoluteTiming @
					If[
						CommutativeQ @ r,
						PrintLog[
							Table[
								DeleteEquivalentSolutions[
									SimplifyValues[RootReduce] @
									SHE[ r, "Knowns" -> p ]
									, r
								],
								{ p, pentSol }
							],
							"Directory" -> file @ "log_hexagon",
							"FileName" -> "log.nb",
							"OpenNotebook" -> False
						],
						(* SolveHexagonEquations returns $Failed for a noncommutative ring *)
						Table[ { }, { p, pentSol } ]
					]
				)
			];

		(* For stage 4: a category without braiding keeps its pentagon solution, so that its
		   pivotal structures still end up in the full solutions. hexSol0 stays what the solver found *)
		hexSol =
			Table[
				If[ hexSol0[[i]] === { }, { pentSol[[i]] }, hexSol0[[i]] ],
				{ i, Length @ hexSol0 }
			];

		(* Stage 3: pivotal fusion categories. pivSol[[i]] are the pivotal structures of pentSol[[i]] *)
		stage[ "stage 3: pivotal structures" ];
		{ t3, pivSol } =
			checkpoint[
				file @ "unique_pivotal_solutions.wxf",
				AbsoluteTiming @
				Table[
					DeleteEquivalentSolutions[ Join[ p, # ]& /@ AllPivotalStructures[ r, p ], r ],
					{ p, pentSol }
				]
			];

		(* Stage 4: braided pivotal fusion categories. Unique braidings with all pivotal structures *)
		stage[ "stage 4: braided pivotal" ];
		{ t4, fullSol } =
			checkpoint[
				file @ "unique_full_solutions.wxf",
				AbsoluteTiming @
				Table[
					DeleteEquivalentSolutions[
						Flatten[
							Table[
								Join[ hSol, pSol ],
								{ hSol, hexSol[[i]] },
								{ pSol, AllPivotalStructures[ r, pentSol[[i]] ] }
							],
							1
						],
						r
					],
					{ i, Length @ pentSol }
				]
			];

		(* The summary is written last: a directory with a summary is finished *)
		stage[ "writing summary" ];
		checkpoint[
			file @ "summary.wxf",
			<|
				"Code"               -> code,
				"Names"              -> Names @ r,
				"SolverTime"         -> t0,
				"NumRawPentagon"     -> Length @ rawSol,
				"PentagonTime"       -> t1,
				"NumPentagon"        -> Length @ pentSol,
				"UnitaryGauge"       -> ( UnitaryGaugeQ[ r, # ]& /@ pentSol ),
				"NumHexagonTime"     -> t2,
				"NumHexagon"         -> Length /@ hexSol0,
				"PivotalTime"        -> t3,
				"NumPivotal"         -> Length /@ pivSol,
				"FullTime"           -> t4,
				"NumFull"            -> Length /@ fullSol
			|>
		]
	];

(* ---------- run the one ring ---------- *)

dir = FileNameJoin @ { $basedir, codetostring @ code };
If[ !DirectoryQ @ dir, CreateDirectory[ dir, CreateIntermediateDirectories -> True ] ];

(* supervise.sh looks for this file: if it is missing after a failure, Mathematica itself
   did not start (licence, installation) and the ring is not blamed *)
Put[ DateString[ "ISODateTime" ], FileNameJoin @ { dir, "worker_started.txt" } ];
Print[ "WORKER_READY ", DateString[ "ISODateTime" ], " ring ", code, " Anyonica ", PacletObject[ "Anyonica" ][ "Version" ] ];

status =
	CheckAbort[
		MemoryConstrained[ computeRing[ code, dir ]; "done", $maxMemory, "out of memory" ],
		"aborted"
	];

stage[ "result: " <> status ];

Exit[
	Switch[ status,
		"done",          If[ FileExistsQ @ FileNameJoin @ { dir, "summary.wxf" }, 0, 4 ],
		"out of memory", 3,
		_,               4
	]
];
