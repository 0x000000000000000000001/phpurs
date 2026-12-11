module Main where

foreign import data Effect :: Type -> Type
data Unit = Unit

type Doc =
  { title :: String
  , markdown :: String
  }

type Rendered =
  { title :: String
  , html :: String
  }

foreign import renderMarkdown :: String -> String
foreign import renderConcurrently :: Array Doc -> Effect (Array Rendered)
foreign import printSummary :: String -> Array Rendered -> Effect Unit
foreign import andThen :: forall a b. Effect a -> (a -> Effect b) -> Effect b

sampleDocs :: Array Doc
sampleDocs =
  [ { title: "Markdown", markdown: "Hello from **phpurs** + `Composer`!" }
  , { title: "Async", markdown: "Rendered concurrently on *Revolt Fibers* via `amphp/amp`." }
  ]

main :: Effect Unit
main =
  let
    heading = renderMarkdown "# phpurs + Composer"
  in
    andThen (renderConcurrently sampleDocs) (printSummary heading)
