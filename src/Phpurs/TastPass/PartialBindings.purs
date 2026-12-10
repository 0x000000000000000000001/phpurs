-- | Reuse a closure binding inside a closed, immediately consumed chain.
-- Types alone do not prove that partial application is pure or terminating:
-- prove the producer grammar and the scalar callback before copying any code.
module Phpurs.TastPass.PartialBindings (optimize, workerBudget) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.Names (freshPrefixFor)
import Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , bounded
  , distinct
  , hasType
  , integer
  , local
  , peel
  , require
  , signature
  , typed
  )
import Phpurs.TastPass.Protocol (Result, privateName, scanGroups, smallModule, unchanged)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn
  ( ExprType(..)
  , Ident(..)
  , Literal(..)
  , ModuleName
  , Qualified(..)
  )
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

workerBudget :: Int
workerBudget = Budget.workerLimit

unary :: ExprType
unary = Func [ Int ] Int

chain :: ExprType
chain = Func [ unary, Int ] Int

builderType :: ExprType
builderType = Func [ Int, unary, Int ] Int

-- All accepted producers have one actual argument and return a chain. Keeping
-- that runtime arity on the private copies allows direct calls without globals.
privateType :: ExprType
privateType = Func [ Int ] chain

type Producer = { body :: NeutralExpr, dependencies :: Set Ident }

type Context = { name :: ModuleName, originals :: Map Ident NeutralExpr }

oneAbs :: NeutralExpr -> Maybe { binder :: Binder, body :: NeutralExpr }
oneAbs expr = case peel expr of
  Abs args body | NEA.length args == 1 -> Just { binder: NEA.head args, body }
  _ -> Nothing

level :: Binder -> Level
level (Tuple _ n) = n

ref :: ExprType -> Binder -> NeutralExpr
ref ty (Tuple name n) = typed ty (NeutralExpr (Local name n))

lambda :: ExprType -> Binder -> NeutralExpr -> NeutralExpr
lambda ty binder body = typed ty (NeutralExpr (Abs (NEA.singleton binder) body))

makeApp1 :: ExprType -> NeutralExpr -> NeutralExpr -> NeutralExpr
makeApp1 ty fn arg = typed ty (NeutralExpr (App fn (NEA.singleton arg)))

callArgs :: NeutralExpr -> Maybe { fn :: NeutralExpr, args :: Array NeutralExpr }
callArgs expr = case peel expr of
  App fn args -> Just { fn, args: NEA.toArray args }
  _ -> Nothing

localCall :: Level -> Array Level -> NeutralExpr -> Boolean
localCall fn levels expr = case callArgs expr of
  Just call -> local fn call.fn && A.length levels == A.length call.args && all identity
    (A.zipWith local levels call.args)
  _ -> false

sameModuleVar :: Context -> NeutralExpr -> Maybe Ident
sameModuleVar ctx expr = case peel expr of
  Var (Qualified (Just mn) name) | mn == ctx.name -> Just name
  _ -> Nothing

-- A neutral producer must literally ignore its first argument and return the
-- second. Its generic TAST signature is checked before specializing the copy.
neutral :: Context -> NeutralExpr -> Maybe Unit
neutral ctx expr = do
  name <- sameModuleVar ctx expr
  original <- Map.lookup name ctx.originals
  require (bounded Budget.inputNodes original)
  sig <- signature original
  require (sig.args == [ Func [ sig.ret ] sig.ret, sig.ret ])
  first <- oneAbs original
  second <- oneAbs first.body
  require (level first.binder /= level second.binder && local (level second.binder) second.body)

-- Induction: construction first builds the shorter chain; binding its callback
-- only returns closures and never invokes that callback. Only this successor
-- shape moves a partial call. Compositions below merely preserve provenance.
proveSuccessor :: Context -> Ident -> NeutralExpr -> Maybe Producer
proveSuccessor ctx name expr = do
  require (bounded Budget.successorNodes expr && hasType builderType expr)
  outer <- oneAbs expr
  case peel outer.body of
    Branch branches fallback | NEA.length branches == 1 -> do
      let Pair condition base = NEA.head branches
      case peel condition of
        PrimOp (Op2 (OpIntOrd OpEq) a b) -> require
          (local (level outer.binder) a && integer b == Just 0)
        _ -> Nothing
      neutral ctx base
      case peel fallback of
        Let accName accLevel recurse rest -> do
          call <- callArgs recurse
          target <- sameModuleVar ctx call.fn
          require (target == name)
          case call.args of
            [ next ] -> case peel next of
              PrimOp (Op2 (OpIntNum OpSubtract) a b) -> require
                (local (level outer.binder) a && integer b == Just 1)
              _ -> Nothing
            _ -> Nothing
          fn <- oneAbs rest
          value <- oneAbs fn.body
          let levels = [ level outer.binder, accLevel, level fn.binder, level value.binder ]
          require (all (\n -> unwrap n >= 0 && unwrap n < Budget.levelBound) levels)
          require
            ( distinct levels && hasType chain rest && hasType unary fn.body && hasType Int
                value.body
            )
          forced <- callArgs value.body
          require (local (level fn.binder) forced.fn)
          case forced.args of
            [ inner ] -> require (localCall accLevel [ level fn.binder, level value.binder ] inner)
            _ -> Nothing
          pure
            ( buildSuccessorBody name outer.binder condition accName accLevel recurse fn.binder
                value.binder
                levels
            )
        _ -> Nothing
    _ -> Nothing

buildSuccessorBody
  :: Ident
  -> Binder
  -> NeutralExpr
  -> Maybe Ident
  -> Level
  -> NeutralExpr
  -> Binder
  -> Binder
  -> Array Level
  -> Producer
buildSuccessorBody name outerBinder condition accName accLevel recurse fnBinder valueBinder levels =
  { body, dependencies: Set.singleton name }
  where
  fresh = Tuple (Just (Ident "bound")) (Level (1 + foldl max 0 (map unwrap levels)))
  acc = ref chain (Tuple accName accLevel)
  bound = makeApp1 unary acc (ref unary fnBinder)
  invoke = makeApp1 Int (ref unary fresh) (ref Int valueBinder)
  result = makeApp1 Int (ref unary fnBinder) invoke
  successor = lambda chain fnBinder
    ( typed unary
        ( NeutralExpr
            ( Let (Just (Ident "bound")) (level fresh) bound
                (lambda unary valueBinder result)
            )
        )
    )
  zero = lambda chain fnBinder (lambda unary valueBinder (ref Int valueBinder))
  body = lambda privateType outerBinder
    ( typed chain
        ( NeutralExpr
            ( Branch
                (NEA.singleton (Pair condition zero))
                (typed chain (NeutralExpr (Let accName accLevel recurse successor)))
            )
        )
    )

-- Closed composition of two already proved chain factories. Calls, captures,
-- operand order and allocation of the composition closures stay in place.
proveComposition :: Context -> Map Ident Producer -> NeutralExpr -> Maybe Producer
proveComposition ctx known expr = do
  require (bounded Budget.compositionNodes expr && hasType builderType expr)
  outer <- oneAbs expr
  case peel outer.body of
    Let _ leftLevel leftCall rest -> case peel rest of
      Let _ rightLevel rightCall inner -> do
        left <- dependency outer.binder leftCall
        right <- dependency outer.binder rightCall
        fn <- oneAbs inner
        value <- oneAbs fn.body
        require
          ( distinct
              [ level outer.binder, leftLevel, rightLevel, level fn.binder, level value.binder ]
          )
        require (hasType chain inner && hasType unary fn.body && hasType Int value.body)
        call <- callArgs value.body
        require (local leftLevel call.fn)
        case call.args of
          [ binding, input ] -> require
            (local (level value.binder) input && localCall rightLevel [ level fn.binder ] binding)
          _ -> Nothing
        pure
          { body: lambda privateType outer.binder outer.body, dependencies: Set.union left right }
      _ -> Nothing
    _ -> Nothing
  where
  dependency binder e = do
    call <- callArgs e
    target <- sameModuleVar ctx call.fn
    source <- Map.lookup target known
    case call.args of
      [ n ] -> require (local (level binder) n && hasType Int n)
      _ -> Nothing
    pure (Set.insert target source.dependencies)

-- The only consumer admitted here is a literal unary integer operation. No
-- unknown callback, FFI, captured value, throwing division, or escaping result.
scalarCallback :: NeutralExpr -> Boolean
scalarCallback expr = case candidate of
  Just _ -> true
  Nothing -> false
  where
  candidate = do
    require (hasType unary expr)
    fn <- oneAbs expr
    require (hasType Int fn.body)
    case peel fn.body of
      PrimOp (Op2 (OpIntNum op) a b) -> do
        require (op == OpAdd || op == OpSubtract || op == OpMultiply)
        require (local (level fn.binder) a)
        _ <- integer b
        pure unit
      _ -> Nothing

scalarInput :: NeutralExpr -> Boolean
scalarInput e = hasType Int e && case peel e of
  Local _ _ -> true
  Lit (LitInt _) -> true
  _ -> false

rename :: ModuleName -> String -> Set Ident -> NeutralExpr -> NeutralExpr
rename mn prefix names (NeutralExpr syntax) = NeutralExpr case syntax of
  Var (Qualified (Just moduleName) name) | moduleName == mn && Set.member name names ->
    Var (Qualified (Just mn) (privateName prefix name))
  _ -> map (rename mn prefix names) syntax

type ScanState = { fuel :: Int, selected :: Set Ident }

scan :: Context -> String -> Map Ident Producer -> NeutralExpr -> State ScanState NeutralExpr
scan ctx prefix producers expr@(NeutralExpr syntax) = do
  state <- get
  if state.fuel <= 0 then pure expr
  else do
    modify_ (\s -> s { fuel = s.fuel - 1 })
    case candidate of
      Just names | Set.size (Set.union names state.selected) <= workerBudget -> do
        modify_ (\s -> s { selected = Set.union names s.selected })
        pure (rename ctx.name prefix names expr)
      _ -> NeutralExpr <$> traverse (scan ctx prefix producers) syntax
  where
  candidate = do
    require (hasType Int expr)
    call <- callArgs expr
    name <- sameModuleVar ctx call.fn
    producer <- Map.lookup name producers
    case call.args of
      [ count, callback, seed ] -> require
        (scalarInput count && scalarCallback callback && scalarInput seed)
      _ -> Nothing
    pure (Set.insert name producer.dependencies)

discoverProducers :: Context -> BackendModule -> Map Ident Producer
discoverProducers ctx mod = foldl discover Map.empty mod.bindings
  where
  -- PBO emits dependencies before their consumers. Forward references and
  -- mutual recursion deliberately remain on the original path.
  discover known group = foldl
    ( \acc (Tuple name expr) ->
        let
          proof =
            if group.recursive then case group.bindings of
              [ _ ] -> proveSuccessor ctx name expr
              _ -> Nothing
            else proveComposition ctx acc expr
        in
          case proof of
            Just producer | Map.size acc < workerBudget -> Map.insert name producer acc
            _ -> acc
    )
    known
    group.bindings

rewriteModule :: BackendModule -> Context -> Map Ident Producer -> Result
rewriteModule mod ctx producers =
  let
    prefix = freshPrefixFor "__phpurs_bind_" mod
    Tuple bindings final = runState
      (scanGroups (scan ctx prefix producers) mod)
      { fuel: Budget.stateFuel, selected: Set.empty }
  in
    if Set.isEmpty final.selected then unchanged mod
    else
      let
        copies = A.mapMaybe
          ( \name -> do
              producer <- Map.lookup name producers
              pure
                { recursive: Set.member name producer.dependencies
                , bindings:
                    [ Tuple (privateName prefix name)
                        (rename mod.name prefix final.selected producer.body)
                    ]
                }
          )
          (Set.toUnfoldable final.selected :: Array Ident)
      in
        { module_: mod { bindings = bindings <> copies }
        , privateNames: Set.map (privateName prefix) final.selected
        }

optimize :: BackendModule -> Result
optimize mod
  | not (smallModule mod) = unchanged mod
  | otherwise =
      let
        ctx = { name: mod.name, originals: Map.fromFoldable (A.concatMap _.bindings mod.bindings) }
        producers = discoverProducers ctx mod
      in
        if Map.isEmpty producers then unchanged mod
        else rewriteModule mod ctx producers
