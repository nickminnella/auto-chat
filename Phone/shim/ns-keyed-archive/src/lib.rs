//! NSKeyedArchiver, as far as the Instruments protocol needs it: plain values,
//! arrays and dictionaries. An archive is a plist holding a flat table of
//! objects that point at each other by UID.

use std::fmt;

use plist::{Dictionary, Uid, Value};

/// Archives nest only a little; this stops one that points at itself.
const MAX_DEPTH: usize = 32;

#[derive(Debug)]
pub struct ConverterError(String);

impl fmt::Display for ConverterError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "not a keyed archive: {}", self.0)
    }
}

impl std::error::Error for ConverterError {}

pub mod encode {
    use super::*;

    pub fn encode_to_bytes(value: Value) -> Result<Vec<u8>, ConverterError> {
        let mut objects = vec![Value::String("$null".into())];
        let root = add(value, &mut objects);
        let mut top = Dictionary::new();
        top.insert("root".into(), Value::Uid(root));
        let mut archive = Dictionary::new();
        archive.insert("$version".into(), 100_000u64.into());
        archive.insert("$archiver".into(), "NSKeyedArchiver".into());
        archive.insert("$top".into(), top.into());
        archive.insert("$objects".into(), Value::Array(objects));
        let mut bytes = Vec::new();
        plist::to_writer_binary(&mut bytes, &Value::Dictionary(archive)).map_err(|e| ConverterError(e.to_string()))?;
        Ok(bytes)
    }

    /// Puts `value` in the object table and says where.
    fn add(value: Value, objects: &mut Vec<Value>) -> Uid {
        let at = objects.len();
        objects.push(Value::Boolean(false)); // held for this object
        let object = match value {
            Value::Array(items) => {
                let items = items.into_iter().map(|item| Value::Uid(add(item, objects))).collect();
                let mut object = class("NSArray", objects);
                object.insert("NS.objects".into(), Value::Array(items));
                object.into()
            }
            Value::Dictionary(entries) => {
                let (mut keys, mut values) = (Vec::new(), Vec::new());
                for (key, value) in entries {
                    keys.push(Value::Uid(add(key.into(), objects)));
                    values.push(Value::Uid(add(value, objects)));
                }
                let mut object = class("NSDictionary", objects);
                object.insert("NS.keys".into(), Value::Array(keys));
                object.insert("NS.objects".into(), Value::Array(values));
                object.into()
            }
            plain => plain,
        };
        objects[at] = object;
        Uid::new(at as u64)
    }

    /// A new object of class `name`, with its class description in the table.
    fn class(name: &str, objects: &mut Vec<Value>) -> Dictionary {
        let mut description = Dictionary::new();
        description.insert("$classname".into(), name.into());
        description.insert("$classes".into(), Value::Array(vec![name.into(), "NSObject".into()]));
        let at = objects.len() as u64;
        objects.push(description.into());
        let mut object = Dictionary::new();
        object.insert("$class".into(), Value::Uid(Uid::new(at)));
        object
    }
}

pub mod decode {
    use super::*;

    pub fn from_bytes(bytes: &[u8]) -> Result<Value, ConverterError> {
        let bad = |what: &str| ConverterError(what.to_string());
        let archive: Value = plist::from_bytes(bytes).map_err(|e| ConverterError(e.to_string()))?;
        let archive = archive.as_dictionary().ok_or_else(|| bad("not a dictionary"))?;
        let objects = archive
            .get("$objects")
            .and_then(Value::as_array)
            .ok_or_else(|| bad("no $objects"))?;
        let top = archive
            .get("$top")
            .and_then(Value::as_dictionary)
            .ok_or_else(|| bad("no $top"))?;
        let root = top
            .get("root")
            .or_else(|| top.values().next())
            .ok_or_else(|| bad("empty $top"))?;
        resolve(root, objects, 0)
    }

    fn resolve(value: &Value, objects: &[Value], depth: usize) -> Result<Value, ConverterError> {
        if depth > MAX_DEPTH {
            return Err(ConverterError("nested too deeply".into()));
        }
        let next = |value: &Value| resolve(value, objects, depth + 1);
        let list = |values: &[Value]| values.iter().map(next).collect::<Result<Vec<_>, _>>();
        Ok(match value {
            Value::Uid(uid) => {
                let object = objects.get(uid.get() as usize);
                next(object.ok_or_else(|| ConverterError("a UID points nowhere".into()))?)?
            }
            Value::Array(values) => Value::Array(list(values)?),
            Value::Dictionary(object) => {
                let keys = object.get("NS.keys").and_then(Value::as_array);
                let values = object.get("NS.objects").and_then(Value::as_array);
                match (keys, values) {
                    (Some(keys), Some(values)) => {
                        let mut out = Dictionary::new();
                        for (key, value) in list(keys)?.into_iter().zip(list(values)?) {
                            let key = match key {
                                Value::String(key) => key,
                                Value::Integer(key) => key.to_string(),
                                other => format!("{other:?}"),
                            };
                            out.insert(key, value);
                        }
                        out.into()
                    }
                    (None, Some(values)) => Value::Array(list(values)?),
                    _ => match ["NS.string", "NS.data", "NS.bytes"]
                        .iter()
                        .find_map(|key| object.get(key))
                    {
                        Some(wrapped) => next(wrapped)?,
                        None => {
                            let mut out = Dictionary::new();
                            for (key, value) in object.iter().filter(|(key, _)| *key != "$class") {
                                out.insert(key.clone(), next(value)?);
                            }
                            out.into()
                        }
                    },
                }
            }
            plain => plain.clone(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_archived_comes_back() {
        let mut inner = Dictionary::new();
        inner.insert("state_description".into(), "Foreground Running".into());
        inner.insert("pid".into(), 42u64.into());
        inner.insert("list".into(), Value::Array(vec![true.into(), Value::Data(vec![1, 2])]));
        for value in [Value::from("text"), Value::from(true), Value::Dictionary(inner)] {
            let bytes = encode::encode_to_bytes(value.clone()).unwrap();
            assert!(bytes.starts_with(b"bplist00"));
            assert_eq!(decode::from_bytes(&bytes).unwrap(), value);
        }
    }

    #[test]
    fn refuses_what_is_not_an_archive_or_points_at_itself() {
        assert!(decode::from_bytes(b"nonsense").is_err());
        let itself = Value::Uid(Uid::new(0));
        let mut top = Dictionary::new();
        top.insert("root".into(), itself.clone());
        let mut archive = Dictionary::new();
        archive.insert("$top".into(), top.into());
        archive.insert("$objects".into(), Value::Array(vec![Value::Array(vec![itself])]));
        let mut looped = Vec::new();
        plist::to_writer_binary(&mut looped, &Value::Dictionary(archive)).unwrap();
        assert!(decode::from_bytes(&looped).unwrap_err().to_string().contains("deeply"));
    }
}
