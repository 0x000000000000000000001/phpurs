-- | O(N) hash-based PHP lowering for `Data.Array.nub` and `Data.Array.nubBy`
-- | over primitive `Int` and `String` arrays.
module Phpurs.CodeGen.Loops.ArrayLoops.Nub
  ( NubKind
  , lowerNub
  , matchCompareNubKind
  , matchOrdNubKind
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (isOrderingTriple, normalizeIterableStmt)
import Phpurs.CodeGen.Loops.Common (flattenAnyCall, incStmt, isQualified, peelTco, pushStmt)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..))

data NubKind = NubInt | NubString

matchOrdNubKindSuffix :: String -> TcoExpr -> Maybe NubKind
matchOrdNubKindSuffix suffix expr
  | isQualified "Data.Ord" ("ordInt" <> suffix) expr = Just NubInt
  | isQualified "Data.Ord" ("ordString" <> suffix) expr = Just NubString
  | otherwise = Nothing

-- | Match a `Data.Ord` dictionary eligible for O(N) hash-set `nub`.
matchOrdNubKind :: TcoExpr -> Maybe NubKind
matchOrdNubKind = matchOrdNubKindSuffix ""

-- | Match a comparator expression (`dict.compare` or `ord*Impl LT EQ GT`)
-- | eligible for O(N) hash-set `nubBy`.
matchCompareNubKind :: TcoExpr -> Maybe NubKind
matchCompareNubKind expr = case peelTco expr of
  Accessor dict (GetProp "compare") -> matchOrdNubKind dict
  _ -> case flattenAnyCall expr of
    Tuple head [ lt, eq, gt ] | isOrderingTriple lt eq gt -> matchOrdNubKindSuffix "Impl" head
    _ -> Nothing

-- | Lower `nub`/`nubBy` into a single linear scan using a PHP hash table
-- | (`$seen`). `NubString` MUST prefix keys with `"\0"` to prevent PHP from
-- | coercing numeric strings to integer keys (e.g. `"01"` colliding with `"1"`).
lowerNub :: Translate -> TranslationContext -> Int -> NubKind -> TcoExpr -> TranslationResult
lowerNub translate ctx nextId nubKind xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__nb_src_" <> show baseId
    lenVar = "__nb_len_" <> show baseId
    outVar = "__nb_out_" <> show baseId
    seenVar = "__nb_seen_" <> show baseId
    iVar = "__nb_i_" <> show baseId
    vVar = "__nb_v_" <> show baseId
    kVar = "__nb_k_" <> show baseId
    checkPush keyVar =
      PhpIf (PhpRaw ("!isset($" <> seenVar <> "[$" <> keyVar <> "])"))
        [ PhpAssignExpr (PhpRaw ("$" <> seenVar <> "[$" <> keyVar <> "]")) (PhpBoolean true)
        , pushStmt outVar (PhpVar vVar)
        ]
        []
    loopBody = case nubKind of
      NubInt ->
        [ PhpAssign vVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar))
        , checkPush vVar
        , incStmt iVar
        ]
      NubString ->
        [ PhpAssign vVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar))
        , PhpAssign kVar (PhpBinOp "." (PhpRaw "\"\\0\"") (PhpVar vVar))
        , checkPush kVar
        , incStmt iVar
        ]
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign seenVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar)) loopBody
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }
