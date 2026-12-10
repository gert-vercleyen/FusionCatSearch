#!/usr/bin/env wolframscript
(* ::Package:: *)

(* make_codes.wls

   Writes the codes of the rings to compute, one per line (e.g. 6_1_0_5), so that
   supervise.sh can go through them. supervise.sh runs this once, when codes.txt
   does not exist yet. By hand:

       wolframscript -file make_codes.wls OUTFILE [VERSIONFILE]

   The selection is the one from finding_cats.wl. Change the settings below.
   You can also edit codes.txt itself afterwards: delete lines, reorder them,
   or put # in front of a line to skip it. *)

args        = Rest @ $ScriptCommandLine;
outfile     = If[ Length @ args >= 1, args[[1]], "codes.txt" ];
versionfile = If[ Length @ args >= 2, args[[2]], None ];

Get @ "Anyonica`";
If[ !MemberQ[ $Packages, "Anyonica`" ], Print[ "Could not load Anyonica" ]; Exit[ 10 ] ];

(* !CHANGE! Largest rank to categorify *)
$maxRank = 10;

(* !CHANGE! Rings below this rank whose list of known categories is empty are skipped.
   In finding_cats.wl this was 8 *)
$skipNoKnownCatsBelowRank = 8;

(* !CHANGE! Extra codes to skip, e.g. { {6,1,0,5}, {7,1,0,7} } *)
extraForbidden = { };

allcodes = FC /@ Cases[ FRL, r_ /; Mult[r] == 1 && Rank[r] <= $maxRank ];

forbiddenCodes =
	Join[
		FC @* ReplaceByKnownRing /@
		Table[ FusionRingPSU2k[i] , {i,9,19} ], (* big PSU(2)_k rings*)
		FC /@
		Cases[
			FRL,
			ring_ /;
			Mult[ring] == 1 &&
			Rank[ring] < $skipNoKnownCatsBelowRank &&
			FusionCategories[ring] === {} (* Skip ones that have no cats for now *)
		],
		extraForbidden
	];

(* Complement also sorts, so small ranks come first *)
codes = SortBy[ Complement[ allcodes, forbiddenCodes ], Length[FSymbols[#]]& ];

Export[ outfile, StringRiffle[ StringRiffle[ ToString /@ #, "_" ]& /@ codes, "\n" ] <> "\n", "Text" ];

If[ versionfile =!= None, Export[ versionfile, PacletObject["Anyonica"]["Version"], "Text" ] ];

Print[ Length @ codes, " codes written to ", outfile ];
