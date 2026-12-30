{-# LANGUAGE OverloadedStrings, TemplateHaskell #-}
-- The two calls of ZotLit's engine.ts, made through the pandoc library.
-- Mirrors Text.Pandoc.App.convertWithOpts' for the options that engine.ts sets. The blocks are those of the pandoc
-- program; the metadata is empty, because engine.ts reads only the blocks.
module Main where
import qualified Control.Exception as E
import qualified Data.ByteString as B
import qualified Data.ByteString.Unsafe as BU
import Data.FileEmbed (embedFile)
import qualified Data.Set as Set
import qualified Data.Text as T
import Data.Text (Text)
import qualified Data.Text.Encoding as TE
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import Foreign
import Foreign.C
import Text.Collate.Lang (Lang (..), parseLang)
import qualified Citeproc as C
import Citeproc.Pandoc ()
import Data.IORef
import Data.Maybe (isNothing)
import qualified Data.Sequence as Seq
import System.IO.Unsafe (unsafePerformIO)
import Text.Pandoc.Builder (Inlines, Many (..), setMeta)
import qualified Text.Pandoc.Builder as PB
import Text.Pandoc.Citeproc (getStyle, processCitationsWith, referencesFromCslJson, referencesFromMeta)
import Text.Pandoc.Walk (query, walk)
import Text.Pandoc.Class
import Text.Pandoc.Definition
import qualified Text.Pandoc.Format as Format
import Text.Pandoc.Logging
import Text.Pandoc.Options
import Text.Pandoc.Readers.CslJson (readCslJson)
import Text.Pandoc.Readers.Markdown (readMarkdown)
import Text.Pandoc.Shared (tabFilter)
import Text.Pandoc.Translations (setTranslations)
import Data.Aeson (encode)
import qualified Data.ByteString.Lazy as BL

main :: IO ()
main = pure ()

type CallPtr = Ptr CChar
foreign export ccall renderBibliography :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO CallPtr
foreign export ccall renderCitations :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO CallPtr

markdownReader :: Text
markdownReader = "markdown+wikilinks_title_after_pipe-blank_before_blockquote-pandoc_title_block-yaml_metadata_block-simple_tables-multiline_tables"

arg :: CallPtr -> Int -> IO (Maybe B.ByteString)
arg p n | n < 0 = pure Nothing
        | otherwise = Just <$> B.packCStringLen (p, n)

-- | One malloc'ed buffer: status (u32, 0 = ok), length (u32), bytes.
respond :: IO B.ByteString -> IO CallPtr
respond act = do
  r <- E.try (act >>= E.evaluate)
  let (st, bs) = case r of
        Right b -> (0, b)
        Left e -> (1, TE.encodeUtf8 (T.pack ("ERROR: " <> E.displayException (e :: E.SomeException))))
  p <- mallocBytes (8 + B.length bs)
  poke (castPtr p) (st :: Word32)
  pokeByteOff p 4 (fromIntegral (B.length bs) :: Word32)
  BU.unsafeUseAsCStringLen bs $ \(s, n) -> copyBytes (p `plusPtr` 8) s n
  pure p

renderBibliography :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO CallPtr
renderBibliography ip il sp sl lp ll = respond $ do
  Just items <- arg ip il
  style <- arg sp sl
  lang <- fmap TE.decodeUtf8 <$> arg lp ll
  convert style lang $ \st mblang -> do
    -- The citations of all items matter to the list only when the style tells citations apart.
    let st' = if disambiguates st then parsed st else (parsed st) { C.styleCitation = empty (C.styleCitation (parsed st)) }
    Pandoc meta _ <- readCslJson def . (: []) . (,) ("/stdin" :: FilePath) =<< source items
    pure (referenceList st' mblang (referencesFromMeta meta))

renderCitations :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO CallPtr
renderCitations tp tl ip il sp sl lp ll = respond $ do
  Just txt <- arg tp tl
  Just items <- arg ip il
  style <- arg sp sl
  lang <- fmap TE.decodeUtf8 <$> arg lp ll
  refs <- keep lastReferences items $
    either (E.throwIO . E.ErrorCall) pure (referencesFromCslJson items) >>= \rs -> rs <$ E.evaluate (length rs)
  convert style lang $ \st _ -> do
    exts <- Format.getExtensionsConfig . Format.formatName <$> flavor >>= \c -> Format.applyExtensionsDiff c =<< flavor
    t <- source txt
    Pandoc meta blocks <- readMarkdown def
      { readerStandalone = False, readerColumns = 72, readerTabStop = 4
      , readerDefaultImageExtension = "", readerExtensions = exts
      , readerAbbreviations = Set.fromList . filter (not . T.null) . T.lines $
          TE.decodeUtf8 $(embedFile "../data/abbreviations") } [("/stdin" :: FilePath, t)]
    let input = Pandoc (setMeta "suppress-bibliography" (MetaBool True) . withLang lang $ meta) blocks
        cited = query (\x -> case x of Cite cs _ -> Set.fromList (map citationId cs); _ -> mempty) input
        -- The list is dropped, but its sort keys decide the numbers and the year suffixes.
        st' = (parsed st) { C.styleBibliography = empty <$> C.styleBibliography (parsed st) }
    Pandoc _ out <- processCitationsWith st' (filter ((`Set.member` cited) . C.unItemId . C.referenceId) refs) input
    pure out
 where flavor = Format.parseFlavoredFormat markdownReader

source :: B.ByteString -> PandocPure Text
source = fmap (tabFilter 4 . T.filter (/= '\r')) . toTextM "/stdin"

empty :: C.Layout a -> C.Layout a
empty l = l { C.layoutElements = [] }

withLang :: Maybe Text -> Meta -> Meta
withLang = maybe id (setMeta "lang" . MetaString)

-- | Runs a call in the state that the pandoc program sets up, and writes the document that it gives.
convert :: Maybe B.ByteString -> Maybe Text -> (Held -> Maybe Lang -> PandocPure [Block]) -> IO B.ByteString
convert style lang act = do
  st <- keep lastStyle style . run $
    withFlag <$> getStyle (Pandoc (maybe mempty (const (setMeta "csl" ("style.csl" :: Text) mempty)) style) [])
  blocks <- run $ do
    mblang <- case lang of
      Nothing -> Nothing <$ setTranslations (Lang "en" Nothing (Just "US") [] [] [])
      Just l -> case parseLang l of
        Left _ -> Nothing <$ report (InvalidLang l)
        Right l' -> Just l' <$ setTranslations l'
    act st mblang
  pure . BL.toStrict $ encode (Pandoc nullMeta blocks) <> "\n"
 where
  run :: PandocPure a -> IO a
  run m = either E.throwIO pure . runPure $ do
    let file (n, c) = insertInFileTree n FileInfo{ infoFileMTime = posixSecondsToUTCTime 0, infoFileContents = c }
    modifyPureState $ \s -> s { stFiles = foldr file mempty
      (("data/data/default.csl", $(embedFile "../data/default.csl")) : [("style.csl", s') | Just s' <- [style]]) }
    setVerbosity ERROR
    setResourcePath ["."]
    setInputFiles ["/stdin"]
    m

-- | The part of 'Text.Pandoc.Citeproc.processCitations' that makes the reference list of a document with no text.
referenceList :: C.Style Inlines -> Maybe Lang -> [C.Reference Inlines] -> [Block]
referenceList st mblang refs = walk unquoteSpan [ Div ("refs", classes, kvs) (PB.toList entries) | not (null entries) ]
 where
  quoteSpan (Quoted _ xs) = Span ("", ["csl-quoted"], []) xs
  quoteSpan x = x
  unquoteSpan (Span ("", ["csl-quoted"], []) xs) = Span nullAttr xs
  unquoteSpan x = x
  -- between the number and the text of an entry
  space ils = case Seq.viewl (unMany ils) of
    Span a@("", ["csl-left-margin"], []) xs Seq.:< rest
      | Just (Span ("", ["csl-right-inline"], []) _) <- Seq.lookup 0 rest
      , null xs || last xs /= Space -> Many (Span a (xs ++ [Space]) Seq.<| rest)
    _ -> ils
  sopts = C.styleOptions st
  result = C.citeproc C.defaultCiteprocOptions { C.linkCitations = False, C.linkBibliography = True } st mblang (map (walk quoteSpan) refs) []
  entries = mconcat [ PB.divWith ("ref-" <> i, ["csl-entry"], []) (PB.para (space o)) | (i, o) <- C.resultBibliography result ]
  kvs = [ ("entry-spacing", T.pack (show n)) | Just n <- [C.styleEntrySpacing sopts] ]
     ++ [ ("line-spacing", T.pack (show n)) | Just n <- [C.styleLineSpacing sopts], n > 1 ]
  classes = "references" : "csl-bib-body" : [ "hanging-indent" | C.styleHangingIndent sopts ]

data Held = Held { parsed :: C.Style Inlines, disambiguates :: Bool }

-- | Can this style change a citation to tell it from another one? Then the citations of all items matter to the list.
withFlag :: C.Style Inlines -> Held
withFlag s = Held s (names || any element (concat (C.layoutElements (C.styleCitation s) : foldr (:) [] (C.styleMacros s))))
 where
  C.DisambiguationStrategy addNames given suffix = C.styleDisambiguation (C.styleOptions s)
  names = addNames || suffix || not (isNothing given)
  element (C.Element t _) = case t of
    C.EGroup _ es -> any element es
    C.ENames _ _ es -> any element es
    C.EChoose bs -> or [ C.WouldDisambiguate `elem` cs || any element es | (_, cs, es) <- bs ]
    _ -> False

-- | The style and the references of the last call, each with its text as the key. Both are immutable values.
lastStyle :: IORef (Maybe (Maybe B.ByteString, Held))
lastStyle = unsafePerformIO (newIORef Nothing)
{-# NOINLINE lastStyle #-}
lastReferences :: IORef (Maybe (B.ByteString, [C.Reference Inlines]))
lastReferences = unsafePerformIO (newIORef Nothing)
{-# NOINLINE lastReferences #-}

keep :: Eq k => IORef (Maybe (k, v)) -> k -> IO v -> IO v
keep ref k make = readIORef ref >>= \held -> case held of
  Just (k', v) | k == k' -> pure v
  _ -> make >>= \v -> v <$ writeIORef ref (Just (k, v))

-- | Two small calls. They evaluate the constants that every call needs: reader tables, locale, collation.
foreign export ccall warmUp :: IO ()
warmUp :: IO ()
warmUp = do
  let items = $(embedFile "data/warm-up.json")
      cites = "[see *also* @a, {p. 3}, \"x\" and \\emph{y}; -@b] @c [chap. 2]"
      with b g = BU.unsafeUseAsCStringLen b (uncurry g)
      none = -1
  with items $ \ip il -> with cites $ \cp cl -> do
    renderBibliography ip il nullPtr none nullPtr none >>= free
    renderCitations cp cl ip il nullPtr none nullPtr none >>= free
