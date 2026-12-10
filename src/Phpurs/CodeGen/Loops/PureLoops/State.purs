-- | Scalar replacement analysis and parallel loop-state jump emission for pure
-- | `Control.Monad.Rec.Class` loops (`tailRec`, `tailRecM`).
module Phpurs.CodeGen.Loops.PureLoops.State
  ( emitLoopJump
  , emitLoopJumpExpr
  , findScalarRecordKeys
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Phpurs.CodeGen.Context (TranslationContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common (StepOut, isCtor1, peelTco)
import Phpurs.CodeGen.Loops.PureLoops.Support (LoopState(..), PureRecKind(..))
import Phpurs.CodeGen.Loops.ScalarRecord
  ( ScalarField
  , collectRecordPropAccesses
  , emitRecordUnpack
  , matchRecordProps
  , propsMatchKeys
  , recordKeySet
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Prop(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level, Pair(..))

-- | Emit a loop-state update (with parallel temp-var commit for scalarized
-- | records so simultaneous swaps stay sound) and jump to `loopLabel`.
emitLoopJump
  :: Translate
  -> TranslationContext
  -> LoopState
  -> String
  -> Int
  -> TcoExpr
  -> StepOut
emitLoopJump translate ctx loopState loopLabel nextId nextArg = case loopState of
  BoxedParam paramVar ->
    let
      res = translateValue translate ctx nextId nextArg
    in
      { stmts: res.stmts <> [ PhpAssign paramVar res.expr, PhpGoto loopLabel ]
      , nextId: res.nextId
      }
  ScalarRecord fields fieldMap ->
    emitScalarRecordJump translate ctx fields fieldMap loopLabel nextId nextArg

emitScalarRecordJump
  :: Translate
  -> TranslationContext
  -> Array ScalarField
  -> Map String String
  -> String
  -> Int
  -> TcoExpr
  -> StepOut
emitScalarRecordJump translate ctx fields fieldMap loopLabel nextId nextArg =
  case matchRecordProps nextArg of
    Just props | propsMatchKeys props fieldMap ->
      let
        evaluated = foldl
          ( \acc (Prop k v) -> case Map.lookup k fieldMap of
              -- `propsMatchKeys` guarantees every key exists in `fieldMap`.
              Nothing -> acc
              Just targetVar ->
                let
                  resV = translateValue translate ctx acc.nextId v
                  tmpVar = "__sr_next_" <> show resV.nextId
                in
                  { stmts: acc.stmts <> resV.stmts <> [ PhpAssign tmpVar resV.expr ]
                  , commits: Array.snoc acc.commits (PhpAssign targetVar (PhpVar tmpVar))
                  , nextId: resV.nextId + 1
                  }
          )
          { stmts: [], commits: [], nextId }
          props
      in
        { stmts: evaluated.stmts <> evaluated.commits <> [ PhpGoto loopLabel ]
        , nextId: evaluated.nextId
        }
    _ ->
      let
        res = translateValue translate ctx nextId nextArg
        dynVar = "__sr_dyn_" <> show res.nextId
      in
        { stmts:
            res.stmts
              <> [ PhpAssign dynVar res.expr ]
              <> emitRecordUnpack dynVar fields
              <> [ PhpGoto loopLabel ]
        , nextId: res.nextId + 1
        }

-- | Emit a loop-state update from an already-translated PHP payload expression
-- | (used when a dynamic `Step` value is unpacked at runtime) and jump.
emitLoopJumpExpr :: LoopState -> String -> Int -> PhpExpr -> StepOut
emitLoopJumpExpr loopState loopLabel nextId payloadExpr = case loopState of
  BoxedParam paramVar ->
    { stmts: [ PhpAssign paramVar payloadExpr, PhpGoto loopLabel ]
    , nextId
    }
  ScalarRecord fields _ ->
    let
      dynVar = "__sr_dyn_" <> show nextId
    in
      { stmts: [ PhpAssign dynVar payloadExpr ] <> emitRecordUnpack dynVar fields
          <> [ PhpGoto loopLabel ]
      , nextId: nextId + 1
      }

-- | Verify that `paramLvl` never escapes `body` and that every `Loop` payload
-- | constructs a record with the same non-empty key set covering all accesses.
findScalarRecordKeys :: PureRecKind -> Level -> TcoExpr -> Maybe (Array String)
findScalarRecordKeys kind paramLvl body = do
  accessedProps <- collectRecordPropAccesses paramLvl body
  let payloads = collectLoopPayloads kind body
  first <- Array.head payloads
  firstKeys <- recordKeySet first
  if Set.isEmpty firstKeys then Nothing
  else if
    all (\p -> recordKeySet p == Just firstKeys) payloads
      && all (\k -> Set.member k firstKeys) accessedProps then
    Just (Array.fromFoldable firstKeys)
  else
    Nothing

collectLoopPayloads :: PureRecKind -> TcoExpr -> Array TcoExpr
collectLoopPayloads kind expr = case peelTco expr of
  Let _ _ _ body -> collectLoopPayloads kind body
  Branch pairs def ->
    Array.concatMap (\(Pair _ b) -> collectLoopPayloads kind b) (NEA.toArray pairs)
      <> collectLoopPayloads kind def
  Fail _ -> []
  _ -> case kind of
    RecPure -> Array.fromFoldable (isCtor1 "Control.Monad.Rec.Class" "Loop" expr)
    RecEither -> case isCtor1 "Data.Either" "Right" expr of
      Just inner -> Array.fromFoldable (isCtor1 "Control.Monad.Rec.Class" "Loop" inner)
      Nothing -> []
    RecMaybe -> case isCtor1 "Data.Maybe" "Just" expr of
      Just inner -> Array.fromFoldable (isCtor1 "Control.Monad.Rec.Class" "Loop" inner)
      Nothing -> []
