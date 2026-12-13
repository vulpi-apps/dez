module main

pub struct NativeError {
pub:
	code    string
	message string
}

pub fn (e NativeError) to_json() string {
	return '{"code":${json_quote(e.code)},"message":${json_quote(e.message)}}'
}

pub fn native_error(code string, message string) string {
	return NativeError{
		code:    code
		message: message
	}.to_json()
}

pub fn native_err(code string, message string) IError {
	return error(native_error(code, message))
}
