-- | Code emission for `Phpurs.TastPass.ListFusion`:
-- | 1. Pure scalar TAST TCO workers for `range -> optional revFilter -> fold`
-- | 2. Guarded packed-array progression workers (`PhpDecl`) for `sum (sieve (range lo hi))`.
module Phpurs.TastPass.ListFusion.Emit
  ( makeAscFilteredLoopWorker
  , makeFilteredLoopWorker
  , makeRangeLoopWorker
  , makeSieveGuardExpr
  , makeSievePhpWorker
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.TastPass.Common.NeutralExpr (int, typed)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), Qualified)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

-- | Emit pure TAST TCO worker for `fold (revFilter pred (range lo hi)) seed`:
-- | `worker lo curr acc = if curr < lo then acc else worker lo (curr - 1) (if pred(curr) then step(acc, curr) else acc)`
makeFilteredLoopWorker
  :: Qualified Ident
  -> Level
  -> NeutralExpr
  -> Level
  -> Level
  -> NeutralExpr
  -> NeutralExpr
makeFilteredLoopWorker name predElemLvl predExpr stepAccLvl stepElemLvl stepBody =
  typed (Func [ Int, Int, Int ] Int) $ NeutralExpr $ Abs
    ( NEA.cons' (Tuple (Just (Ident "lo")) (Level 0))
        [ Tuple (Just (Ident "curr")) (Level 1)
        , Tuple (Just (Ident "acc")) (Level 2)
        ]
    )
    body
  where
  lo = typed Int (NeutralExpr (Local (Just (Ident "lo")) (Level 0)))
  curr = typed Int (NeutralExpr (Local (Just (Ident "curr")) (Level 1)))
  acc = typed Int (NeutralExpr (Local (Just (Ident "acc")) (Level 2)))
  condExit = NeutralExpr (PrimOp (Op2 (OpIntOrd OpLt) curr lo))
  nextCurr = typed Int (NeutralExpr (PrimOp (Op2 (OpIntNum OpSubtract) curr (int 1))))
  predRebound = substLvl predElemLvl curr predExpr
  stepRebound = substTwoLvls stepAccLvl acc stepElemLvl curr stepBody
  recurseWith nextAcc = typed Int
    (NeutralExpr (App (NeutralExpr (Var name)) (NEA.cons' lo [ nextCurr, nextAcc ])))
  stepBranch = typed Int
    ( NeutralExpr
        (Branch (NEA.singleton (Pair predRebound (recurseWith stepRebound))) (recurseWith acc))
    )
  body = typed Int (NeutralExpr (Branch (NEA.singleton (Pair condExit acc)) stepBranch))

-- | Emit ascending filtered TCO worker for `foldl (filter pred (range lo hi)) seed`:
-- | `worker hi curr acc = if curr > hi then acc else worker hi (curr + 1) (if pred(curr) then step(acc, curr) else acc)`
makeAscFilteredLoopWorker
  :: Qualified Ident
  -> Level
  -> NeutralExpr
  -> Level
  -> Level
  -> NeutralExpr
  -> NeutralExpr
makeAscFilteredLoopWorker name predElemLvl predExpr stepAccLvl stepElemLvl stepBody =
  typed (Func [ Int, Int, Int ] Int) $ NeutralExpr $ Abs
    ( NEA.cons' (Tuple (Just (Ident "hi")) (Level 0))
        [ Tuple (Just (Ident "curr")) (Level 1)
        , Tuple (Just (Ident "acc")) (Level 2)
        ]
    )
    body
  where
  hi = typed Int (NeutralExpr (Local (Just (Ident "hi")) (Level 0)))
  curr = typed Int (NeutralExpr (Local (Just (Ident "curr")) (Level 1)))
  acc = typed Int (NeutralExpr (Local (Just (Ident "acc")) (Level 2)))
  condExit = NeutralExpr (PrimOp (Op2 (OpIntOrd OpGt) curr hi))
  nextCurr = typed Int (NeutralExpr (PrimOp (Op2 (OpIntNum OpAdd) curr (int 1))))
  predRebound = substLvl predElemLvl curr predExpr
  stepRebound = substTwoLvls stepAccLvl acc stepElemLvl curr stepBody
  recurseWith nextAcc = typed Int
    (NeutralExpr (App (NeutralExpr (Var name)) (NEA.cons' hi [ nextCurr, nextAcc ])))
  stepBranch = typed Int
    ( NeutralExpr
        (Branch (NEA.singleton (Pair predRebound (recurseWith stepRebound))) (recurseWith acc))
    )
  body = typed Int (NeutralExpr (Branch (NEA.singleton (Pair condExit acc)) stepBranch))

-- | Emit pure TAST TCO worker for `fold (range lo hi) seed` (ascending order `[lo..hi]`):
-- | `worker hi curr acc = if curr > hi then acc else worker hi (curr + 1) (step(acc, curr))`
makeRangeLoopWorker
  :: Qualified Ident -> Level -> Level -> NeutralExpr -> NeutralExpr
makeRangeLoopWorker name stepAccLvl stepElemLvl stepBody =
  typed (Func [ Int, Int, Int ] Int) $ NeutralExpr $ Abs
    ( NEA.cons' (Tuple (Just (Ident "hi")) (Level 0))
        [ Tuple (Just (Ident "curr")) (Level 1)
        , Tuple (Just (Ident "acc")) (Level 2)
        ]
    )
    body
  where
  hi = typed Int (NeutralExpr (Local (Just (Ident "hi")) (Level 0)))
  curr = typed Int (NeutralExpr (Local (Just (Ident "curr")) (Level 1)))
  acc = typed Int (NeutralExpr (Local (Just (Ident "acc")) (Level 2)))
  condExit = NeutralExpr (PrimOp (Op2 (OpIntOrd OpGt) curr hi))
  nextCurr = typed Int (NeutralExpr (PrimOp (Op2 (OpIntNum OpAdd) curr (int 1))))
  stepRebound = substTwoLvls stepAccLvl acc stepElemLvl curr stepBody
  recurse = typed Int
    (NeutralExpr (App (NeutralExpr (Var name)) (NEA.cons' hi [ nextCurr, stepRebound ])))
  body = typed Int (NeutralExpr (Branch (NEA.singleton (Pair condExit acc)) recurse))

-- | Guarded call to the packed-array progression sieve worker, falling back to
-- | `originalExpr` outside `2 <= lo <= hi <= progressionSieveLimit`.
makeSieveGuardExpr
  :: Qualified Ident -> NeutralExpr -> NeutralExpr -> NeutralExpr -> NeutralExpr -> NeutralExpr
makeSieveGuardExpr workerQual loExpr hiExpr seedExpr originalExpr =
  typed Int (NeutralExpr (Branch (NEA.singleton (Pair inBounds fastCall)) originalExpr))
  where
  ge2 = NeutralExpr (PrimOp (Op2 (OpIntOrd OpGte) loExpr (int 2)))
  leHi = NeutralExpr (PrimOp (Op2 (OpIntOrd OpLte) loExpr hiExpr))
  hiCap = NeutralExpr (PrimOp (Op2 (OpIntOrd OpLte) hiExpr (int Budget.progressionSieveLimit)))
  inBounds = typed Boolean
    ( NeutralExpr
        ( PrimOp
            ( Op2 OpBooleanAnd ge2
                (NeutralExpr (PrimOp (Op2 OpBooleanAnd leHi hiCap)))
            )
        )
    )
  fastCall = typed Int
    (NeutralExpr (App (NeutralExpr (Var workerQual)) (NEA.cons' loExpr [ hiExpr, seedExpr ])))

-- | Native packed-array boolean progression marker:
-- | Marks multiples starting from `2 * i` (not `i * i`) so arbitrary lower
-- | bounds `lo >= 2` preserve exact semantics when composite numbers start the range.
makeSievePhpWorker :: String -> PhpDecl
makeSievePhpWorker fullName =
  { identifier: fullName
  , expression: PhpPrivateFunction fullName
      [ { name: "lo", type_: "int" }
      , { name: "hi", type_: "int" }
      , { name: "seed", type_: "int" }
      ]
      ""
      [ PhpRaw
          ( "$marks = \\array_fill(0, $hi + 1, false);\n"
              <> "$acc = $seed;\n"
              <> "for ($i = $lo; $i <= $hi; ++$i) {\n"
              <> "  if (!$marks[$i]) {\n"
              <> "    $acc += $i;\n"
              <> "    for ($m = $i + $i; $m <= $hi; $m += $i) {\n"
              <> "      $marks[$m] = true;\n"
              <> "    }\n"
              <> "  }\n"
              <> "}\n"
              <> "return $acc;"
          )
      ]
  }

substLvl :: Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
substLvl target rep = go
  where
  go (NeutralExpr syn) = case syn of
    Local _ l | l == target -> rep
    other -> NeutralExpr (map go other)

substTwoLvls :: Level -> NeutralExpr -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
substTwoLvls t1 r1 t2 r2 = go
  where
  go (NeutralExpr syn) = case syn of
    Local _ l | l == t1 -> r1
    Local _ l | l == t2 -> r2
    other -> NeutralExpr (map go other)
