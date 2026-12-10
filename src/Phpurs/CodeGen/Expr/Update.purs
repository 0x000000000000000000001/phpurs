-- | Record-update fusion and the typed re-entry that selects it.
-- | A closed record whose every field is updated can be built directly without
-- | cloning the base object; open rows, partial updates and ambiguous paths
-- | keep the clone path.
module Phpurs.CodeGen.Expr.Update
  ( translateTyped
  , translateUpdate
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.TcoHelpers (peelType)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Prop(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..))

type FusedAcc =
  { stmts :: Array PhpExpr
  , values :: Map String PhpExpr
  , nextId :: Int
  }

type UpdatePath = { root :: TcoExpr, path :: Array String }

tryFusedUpdate
  :: Translate
  -> TranslationContext
  -> Int
  -> UpdatePath
  -> Array (Tuple String ExprType)
  -> Array (Prop TcoExpr)
  -> Maybe TranslationResult
tryFusedUpdate translate ctx nextId path fields props
  | not (hasAllRecordFields fields props) = Nothing
  | otherwise =
      let
        fieldTypes = Map.fromFoldable fields
        initial = { stmts: [], values: Map.empty, nextId }
      in
        map (buildFusedRecord fields)
          (Array.foldl (fuseField translate ctx path fieldTypes) (Just initial) props)

hasAllRecordFields :: Array (Tuple String ExprType) -> Array (Prop TcoExpr) -> Boolean
hasAllRecordFields fields props =
  let
    labels = map (\(Tuple label _) -> label) fields
    keys = map (\(Prop key _) -> key) props
  in
    not (Array.null labels)
      && not (Array.null keys)
      && Array.length keys == Array.length labels
      && Array.sort keys == Array.sort labels

fuseField
  :: Translate
  -> TranslationContext
  -> UpdatePath
  -> Map String ExprType
  -> Maybe FusedAcc
  -> Prop TcoExpr
  -> Maybe FusedAcc
fuseField _ _ _ _ Nothing _ = Nothing
fuseField translate ctx path fieldTypes (Just acc) (Prop key value) = do
  fieldType <- Map.lookup key fieldTypes
  let
    fusedNested = do
      nested <- nestedUpdate fieldType value
      nestedPath <- updatePath nested.base
      if sameRoot path.root nestedPath.root && nestedPath.path == (path.path <> [ key ]) then do
        nestedFields <- recordFields fieldType
        result <- tryFusedUpdate translate ctx acc.nextId nestedPath nestedFields nested.props
        Just
          { stmts: acc.stmts <> result.stmts
          , values: Map.insert key result.expr acc.values
          , nextId: result.nextId
          }
      else Nothing
  case fusedNested of
    Just updated -> Just updated
    Nothing -> plainFusedValue translate ctx acc key value

plainFusedValue
  :: Translate -> TranslationContext -> FusedAcc -> String -> TcoExpr -> Maybe FusedAcc
plainFusedValue translate ctx acc key value =
  let
    result = translateValue translate ctx acc.nextId value
  in
    Just
      { stmts: acc.stmts <> result.stmts
      , values: Map.insert key result.expr acc.values
      , nextId: result.nextId
      }

buildFusedRecord :: Array (Tuple String ExprType) -> FusedAcc -> TranslationResult
buildFusedRecord fields built =
  { stmts: built.stmts
  , expr: PhpAssocArray
      ( map
          ( \(Tuple label _) ->
              { key: label
              , value: fromMaybe PhpNull (Map.lookup label built.values)
              }
          )
          fields
      )
  , nextId: built.nextId
  }

translateTyped :: Translate -> TranslationContext -> Int -> ExprType -> TcoExpr -> TranslationResult
translateTyped translate ctx nextId ty tcoExpr@(TcoExpr _ syntax) = case syntax of
  Typed innerTy inner ->
    let
      selected = case recordFields innerTy of
        Just _ -> innerTy
        Nothing -> ty
    in
      translateTyped translate ctx nextId selected inner
  Update base props ->
    fromMaybe (translate ctx nextId tcoExpr) do
      fields <- recordFields ty
      path <- updatePath base
      tryFusedUpdate translate ctx nextId path fields props
  _ -> translate ctx nextId tcoExpr

translateUpdate
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array (Prop TcoExpr)
  -> TranslationResult
translateUpdate translate ctx nextId e props =
  let
    resE = translateValue translate ctx nextId e
    tmpVar = "__obj" <> show resE.nextId
    accProps = foldl
      ( \acc (Prop key val) ->
          let
            resVal = translateValue translate ctx acc.nextId val
          in
            { stmts: acc.stmts <> resVal.stmts <>
                [ PhpAssignExpr (PhpRecordAccess (PhpVar tmpVar) key) resVal.expr ]
            , nextId: resVal.nextId
            }
      )
      { stmts: [], nextId: resE.nextId + 1 }
      props
  in
    { stmts: resE.stmts <> [ PhpAssign tmpVar (PhpClone resE.expr) ] <> accProps.stmts
    , expr: PhpVar tmpVar
    , nextId: accProps.nextId
    }

recordFields :: ExprType -> Maybe (Array (Tuple String ExprType))
recordFields = case _ of
  Record (Row fields Nothing) -> Just fields
  _ -> Nothing

sameRoot :: TcoExpr -> TcoExpr -> Boolean
sameRoot left right =
  let
    TcoExpr _ a = peelType left
    TcoExpr _ b = peelType right
  in
    case a, b of
      Local ident level, Local ident2 level2 -> localId ident level == localId ident2 level2
      Var (Qualified moduleName ident), Var (Qualified moduleName2 ident2) ->
        moduleName == moduleName2 && ident == ident2
      _, _ -> false

updatePath :: TcoExpr -> Maybe UpdatePath
updatePath expr = case peelType expr of
  -- A global read may be a demand-time FFI getter and must still be evaluated
  -- on the original path. Only local roots are proven side-effect free.
  root@(TcoExpr _ (Local _ _)) -> Just { root, path: [] }
  TcoExpr _ (Var _) -> Nothing
  TcoExpr _ (Accessor inner (GetProp key)) ->
    (\found -> found { path = found.path <> [ key ] }) <$> updatePath inner
  _ -> Nothing

nestedUpdate :: ExprType -> TcoExpr -> Maybe { base :: TcoExpr, props :: Array (Prop TcoExpr) }
nestedUpdate fieldType expr = case peelType expr of
  TcoExpr _ (Update base props) -> case recordFields fieldType of
    Just _ -> Just { base, props }
    Nothing -> Nothing
  _ -> Nothing
