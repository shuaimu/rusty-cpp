struct Drop {
    a: i32,
}

struct S {
    a: i32,
}

impl Drop for S {
    fn drop(&mut self) {
        println!("{}", self.a);
    }
}

fn main() {
    let s = S { a: 1 };
}
