struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn eat(d: D) {
    println!("{}", 10);
}

fn run(c: bool) {
    let mut x = D { id: 1 };
    if c {
        eat(x);
    }
    x = D { id: 2 };
    println!("{}", 0);
}

// Whether the old value is dropped is decided at run time.
fn main() {
    run(true);
    run(false);
}
